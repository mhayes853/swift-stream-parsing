// Out of the umbrella header because `immintrin.h` in a modular header forces
// `_Builtin_intrinsics`, which some x86-64 SDKs cannot build. Nothing is lost: `target("avx2")`
// already bars inlining into a baseline caller.
#include "UTF8.h"

// MARK: - x86: the UTF-8 validator
//
// Keiser and Lemire's lookup kernel (UTF8.h) at 32 bytes a block; AVX2 or nothing.
#if defined(__x86_64__)

#include <string.h>

// A toolchain without C11 atomics gets a plain `int` for the feature cache: that race is benign in
// practice on x86, and losing the tier over a missing header would not be.
#if defined(__STDC_NO_ATOMICS__)
#define STREAM_PARSING_ATOMIC_INT int
#define STREAM_PARSING_RELAXED_LOAD(p) (*(p))
#define STREAM_PARSING_RELAXED_STORE(p, v) (*(p) = (v))
#else
#include <stdatomic.h>
#define STREAM_PARSING_ATOMIC_INT _Atomic int
#define STREAM_PARSING_RELAXED_LOAD(p) atomic_load_explicit(p, memory_order_relaxed)
#define STREAM_PARSING_RELAXED_STORE(p, v) atomic_store_explicit(p, v, memory_order_relaxed)
#endif

#define STREAM_PARSING_AVX2_FN static __attribute__((target("avx2")))

// A window on it keeps the last lanes of a register.
static const uint8_t stream_parsing_utf8_run_mask[35 + 32] = {
  [35] = 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
  0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
  0xFF
};

// The 32 bytes ending `back` before `end`, the end of a run `count` bytes long. Bytes ahead of the
// run read as zero, which is ASCII.
STREAM_PARSING_AVX2_FN __m256i
stream_parsing_utf8_short_run(const unsigned char *end, ptrdiff_t count, ptrdiff_t back) {
  return _mm256_and_si256(
      _mm256_loadu_si256((const __m256i *)(end - 32 - back)),
      _mm256_loadu_si256((const __m256i *)(stream_parsing_utf8_run_mask + 3 + count - back)));
}

// Nothing outside `[0, to)` is read. The tail block overlaps bytes already checked rather than
// going through a zeroed stack scratch, whose variable-length `memcpy`s and unforwardable reloads
// cost 6-30 byte runs 13.5 against 5.9 ns. PROGRESSION.md, "Landed: the x86-64 UTF-8 validator
// keeps every byte in registers".
STREAM_PARSING_AVX2_FN int
stream_parsing_utf8_validate_avx2(const unsigned char *p, ptrdiff_t from, ptrdiff_t to) {
  const ptrdiff_t count = to - from;
  const __m256i ph = STREAM_PARSING_BLOCK_TABLE(stream_parsing_utf8_tables[0]);
  const __m256i pl = STREAM_PARSING_BLOCK_TABLE(stream_parsing_utf8_tables[1]);
  const __m256i ch = STREAM_PARSING_BLOCK_TABLE(stream_parsing_utf8_tables[2]);

  if (count < 32) {
    unsigned char scratch[35 + 32];
    const unsigned char *end = p + to;
    if (__builtin_expect(to < 35, 0)) {
      // There are not 35 bytes behind `to` to load.
      memset(scratch, 0, 35);
      memcpy(scratch + 35, p + from, (size_t)count);
      end = scratch + 35 + count;
    }
    const __m256i errors = stream_parsing_utf8_errors(
        stream_parsing_utf8_short_run(end, count, 0), stream_parsing_utf8_short_run(end, count, 1),
        stream_parsing_utf8_short_run(end, count, 2), stream_parsing_utf8_short_run(end, count, 3),
        ph, pl, ch);
    return _mm256_testz_si256(errors, errors);
  }

  const __m256i first = _mm256_loadu_si256((const __m256i *)(p + from));
  // Zero in the low half, `first`'s low half in the high one: what `vpalignr` shifts in from.
  const __m256i before = _mm256_permute2x128_si256(first, first, 0x08);
  const __m256i first1 = _mm256_alignr_epi8(first, before, 15);
  const __m256i first2 = _mm256_alignr_epi8(first, before, 14);
  __m256i errors = stream_parsing_utf8_errors(
      first, first1, first2, _mm256_alignr_epi8(first, before, 13), ph, pl, ch);

  ptrdiff_t i = from + 32;
  for (; i + 64 <= to; i += 64) {
    const __m256i low = STREAM_PARSING_UTF8_BLOCK(p + i);
    const __m256i high = STREAM_PARSING_UTF8_BLOCK(p + i + 32);
    errors = _mm256_or_si256(errors, _mm256_or_si256(low, high));
  }
  if (i + 32 <= to) {
    errors = _mm256_or_si256(errors, STREAM_PARSING_UTF8_BLOCK(p + i));
    i += 32;
  }
  if (i < to) {
    const unsigned char *q = p + to - 32;
    if (__builtin_expect(count >= 35, 1)) {
      errors = _mm256_or_si256(errors, STREAM_PARSING_UTF8_BLOCK(q));
    } else {
      // 33 or 34 bytes: the views two and three back would reach ahead of `from`; what belongs
      // there is `first`'s own views.
      errors = _mm256_or_si256(
          errors,
          stream_parsing_utf8_errors(
              _mm256_loadu_si256((const __m256i *)q), _mm256_loadu_si256((const __m256i *)(q - 1)),
              count == 34 ? first : first1, count == 34 ? first1 : first2, ph, pl, ch));
    }
  }
  return _mm256_testz_si256(errors, errors);
}

// MARK: - x86: the string run scanner, wide tier
//
// `containsNonASCII` must stay exact: an ASCII run skips validation.
__attribute__((target("avx2"))) ptrdiff_t
stream_parsing_string_run_avx2(const void *base, ptrdiff_t from, ptrdiff_t to,
                               int *out_non_ascii) {
  const unsigned char *p = (const unsigned char *)base;
  const __m256i quote = _mm256_set1_epi8('"');
  const __m256i escape = _mm256_set1_epi8('\\');
  const __m256i control = _mm256_set1_epi8(0x1F);
  __m256i seen = _mm256_setzero_si256();
  ptrdiff_t i = from;

  for (; i + 32 <= to; i += 32) {
    __m256i c = _mm256_loadu_si256((const __m256i *)(p + i));
    __m256i hit = _mm256_or_si256(
        _mm256_or_si256(_mm256_cmpeq_epi8(c, quote), _mm256_cmpeq_epi8(c, escape)),
        _mm256_cmpeq_epi8(_mm256_min_epu8(c, control), c));  // c <= 0x1F
    unsigned m = (unsigned)_mm256_movemask_epi8(hit);
    if (m) {
      unsigned lane = (unsigned)__builtin_ctz(m);
      unsigned high = (unsigned)_mm256_movemask_epi8(c) & ((1u << lane) - 1u);
      *out_non_ascii = ((unsigned)_mm256_movemask_epi8(seen) | high) != 0;
      return i + (ptrdiff_t)lane;
    }
    seen = _mm256_or_si256(seen, c);
  }

  int hi = _mm256_movemask_epi8(seen) != 0;
  for (; i < to; ++i) {
    unsigned char b = p[i];
    if (b == '"' || b == '\\' || b < 0x20) break;
    hi |= (b >= 0x80);
  }
  *out_non_ascii = hi;
  return i;
}

// MARK: - x86: the 64-byte block classifiers
//
// The NEON kernels in StreamParsingShims.h restated for AVX2. `vpshufb` zeroes any lane whose index
// byte has its high bit set, so the low-nibble tables take the raw byte.
#define STREAM_PARSING_BLOCK_FN __attribute__((target("avx2,bmi,bmi2,pclmul")))

// Bit i becomes the XOR of bits 0...i: one carryless multiply by all ones.
STREAM_PARSING_BLOCK_FN static inline uint64_t
stream_parsing_block_prefix_xor(uint64_t bitmask) {
  __m128i product = _mm_clmulepi64_si128(
      _mm_cvtsi64_si128((long long)bitmask), _mm_set1_epi8((char)0xFF), 0);
  return (uint64_t)_mm_cvtsi128_si64(product);
}

// Not `vpcmpgtb`: it is signed and would count every byte >= 0x80, valid inside a string, as below
// 0x20.
STREAM_PARSING_BLOCK_FN static inline __m256i
stream_parsing_block_control(__m256i v) {
  return _mm256_cmpeq_epi8(_mm256_min_epu8(v, _mm256_set1_epi8(0x1F)), v);
}

STREAM_PARSING_BLOCK_FN static inline uint32_t
stream_parsing_block_any_control(__m256i v0, __m256i v1) {
  return _mm256_movemask_epi8(stream_parsing_block_control(_mm256_min_epu8(v0, v1))) != 0;
}

// Byte for byte the NEON kernel's, which documents the encoding.
static const uint8_t stream_parsing_skip_lo_table[16] = {
  0x46, 0x64, 0x66, 0x64, 0x64, 0x6C, 0x64, 0x64,
  0x64, 0x65, 0x65, 0xF2, 0x22, 0xF3, 0x22, 0x20
};
static const uint8_t stream_parsing_skip_hi_table[16] = {
  0x01, 0x00, 0x02, 0x04, 0x08, 0x90, 0x20, 0xC0,
  0, 0, 0, 0, 0, 0, 0, 0
};

STREAM_PARSING_BLOCK_FN static inline __attribute__((always_inline)) stream_parsing_skip_classes
stream_parsing_skip_block_classes(
  const uint8_t *p, uint64_t in_string_carry, uint64_t ends_odd_carry
) {
  const __m256i v0 = _mm256_loadu_si256((const __m256i *)p);
  const __m256i v1 = _mm256_loadu_si256((const __m256i *)(p + 32));

  const __m256i backslash_byte = _mm256_set1_epi8('\\');
  const __m256i quote_byte = _mm256_set1_epi8('"');
  uint64_t backslash = stream_parsing_block_mask(
      _mm256_cmpeq_epi8(v0, backslash_byte), _mm256_cmpeq_epi8(v1, backslash_byte));
  uint64_t quote = stream_parsing_block_mask(
      _mm256_cmpeq_epi8(v0, quote_byte), _mm256_cmpeq_epi8(v1, quote_byte));
  quote &= ~stream_parsing_find_escaped(backslash, &ends_odd_carry);
  uint64_t in_string = stream_parsing_block_prefix_xor(quote) ^ in_string_carry;

  stream_parsing_skip_classes out;
  out.in_string = (uint64_t)((int64_t)in_string >> 63);
  out.ends_odd = ends_odd_carry;
  out.non_ascii = _mm256_movemask_epi8(_mm256_or_si256(v0, v1)) != 0;

  // Edge to edge inside a string there are no brackets by construction.
  if (quote == 0 && in_string == ~(uint64_t)0) {
    out.brackets = 0;
    out.needs_scalar = stream_parsing_block_any_control(v0, v1);
    return out;
  }

  const __m256i lo_table = STREAM_PARSING_BLOCK_TABLE(stream_parsing_skip_lo_table);
  const __m256i hi_table = STREAM_PARSING_BLOCK_TABLE(stream_parsing_skip_hi_table);
  const __m256i low_nibble = _mm256_set1_epi8(0x0F);
  const __m256i accepted_bits = _mm256_set1_epi8(0x7F);
  const __m256i zero = _mm256_setzero_si256();

  __m256i c0 = _mm256_and_si256(
      _mm256_shuffle_epi8(lo_table, v0),
      _mm256_shuffle_epi8(hi_table, _mm256_and_si256(_mm256_srli_epi16(v0, 4), low_nibble)));
  __m256i c1 = _mm256_and_si256(
      _mm256_shuffle_epi8(lo_table, v1),
      _mm256_shuffle_epi8(hi_table, _mm256_and_si256(_mm256_srli_epi16(v1, 4), low_nibble)));

  uint64_t unaccepted = stream_parsing_block_mask(
      _mm256_cmpeq_epi8(_mm256_and_si256(c0, accepted_bits), zero),
      _mm256_cmpeq_epi8(_mm256_and_si256(c1, accepted_bits), zero));
  // The bracket class is bit 7, which is the bit `vpmovmskb` reads.
  uint64_t brackets = stream_parsing_block_mask(c0, c1);
  uint64_t control = stream_parsing_block_mask(
      stream_parsing_block_control(v0), stream_parsing_block_control(v1));

  out.brackets = brackets & ~in_string;
  out.needs_scalar = ((control & in_string) | (unaccepted & ~in_string)) != 0;
  return out;
}

// One block on its own, for the tests; the parser takes the loop below.
STREAM_PARSING_BLOCK_FN stream_parsing_skip_classes
stream_parsing_classify_skip_block(
  const uint8_t *p, uint64_t in_string_carry, uint64_t ends_odd_carry
) {
  return stream_parsing_skip_block_classes(p, in_string_carry, ends_odd_carry);
}

// In C because the Swift loop called the kernel per block, rebuilding its ten constants and
// returning through memory each time. PROGRESSION.md, "Landed: the skip loop in C on x86-64".
//
// A block that fails UTF-8 goes to the scalar loop from its first byte, as every block the
// classifier will not judge does, so whichever fault or close comes first is found there, in order.
STREAM_PARSING_BLOCK_FN int
stream_parsing_skip_blocks_avx2(const uint8_t *base, ptrdiff_t to, ptrdiff_t end_depth,
                                stream_parsing_skip_state *state) {
  const __m256i ph = STREAM_PARSING_BLOCK_TABLE(stream_parsing_utf8_tables[0]);
  const __m256i pl = STREAM_PARSING_BLOCK_TABLE(stream_parsing_utf8_tables[1]);
  const __m256i ch = STREAM_PARSING_BLOCK_TABLE(stream_parsing_utf8_tables[2]);
  ptrdiff_t p = state->position;
  ptrdiff_t depth = state->depth;
  uint64_t containers = state->containers;
  uint64_t in_string = 0;
  uint64_t ends_odd = 0;
  // Whether the block before `p` held a non-ASCII byte, so that `p` may cut a sequence.
  uint32_t previous_non_ascii = 0;
  int at_bracket = 0;

  for (; p + 64 <= to; p += 64) {
    const stream_parsing_skip_classes classes =
        stream_parsing_skip_block_classes(base + p, in_string, ends_odd);
    if (__builtin_expect(classes.needs_scalar != 0, 0)) break;

    // Unlikely only so that the vectors it needs are the ones that spill.
    if (__builtin_expect((classes.non_ascii | previous_non_ascii) != 0, 0)) {
      if (classes.non_ascii != 0) {
        // The bytes in front of the first block end no sequence, but there may not be three of them
        // to load.
        uint8_t lead[3 + 32];
        const uint8_t *first = base + p;
        if (__builtin_expect(p < 3, 0)) {
          memset(lead, 0, 3);
          first = memcpy(lead + 3, first, 32);
        }
        const __m256i errors = _mm256_or_si256(STREAM_PARSING_UTF8_BLOCK(first),
                                               STREAM_PARSING_UTF8_BLOCK(base + p + 32));
        if (!_mm256_testz_si256(errors, errors)) break;
      } else if (stream_parsing_utf8_cut(base + p) != 0) {
        break;
      }
      previous_non_ascii = classes.non_ascii;
    }

    for (uint64_t brackets = classes.brackets; brackets != 0; brackets &= brackets - 1) {
      const ptrdiff_t at = p + (ptrdiff_t)__builtin_ctzll(brackets);
      const uint8_t byte = base[at];
      // Openers carry bit 1, braces bit 5.
      const uint64_t object = (byte >> 5) & 1;
      if (byte & 0x02) {
        if (__builtin_expect(depth >= 64, 0)) {
          p = at;
          at_bracket = 1;
          goto done;
        }
        containers = (containers & ~(1ULL << depth)) | (object << depth);
        depth += 1;
      } else {
        if (depth - 1 == end_depth || __builtin_expect(depth <= 0, 0)
            || __builtin_expect(((containers >> (depth - 1)) & 1) != object, 0)) {
          p = at;
          at_bracket = 1;
          goto done;
        }
        depth -= 1;
      }
    }

    in_string = classes.in_string;
    ends_odd = classes.ends_odd;
  }

done:
  *state = (stream_parsing_skip_state){ p, depth, containers, in_string, ends_odd };
  return at_bracket;
}

// Each table names, for a low nibble, the one byte of its class a lane could be, so a lookup and
// one compare answer the class (simdjson's spelling). Fillers must differ from every byte that
// indexes them.
//
// Separators are compared with bit 5 set, which folds `[` and `]` onto `{` and `}`. `:`, form feed
// and 0x1A come along; a number in front of any of them ends there and the walk rejects the byte
// after it, at the offset and for the reason the scalar ladder does.
static const uint8_t stream_parsing_structural_ws_table[16] = {
  0x20, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
  0xFF, 0x09, 0x0A, 0xFF, 0xFF, 0x0D, 0xFF, 0x00
};
static const uint8_t stream_parsing_structural_separator_table[16] = {
  0, 0, 0, 0, 0, 0, 0, 0, 0, 0, ':', '{', ',', '}', 0, 0
};

// Unlike the NEON kernel, this leaves a byte no token starts with in `starts`, where the walk
// rejects it as the ladder would. That saves two lookups a lane and a movemask pair; the movemasks
// and the compares in front of them share the two ports that bound the kernel. PROGRESSION.md,
// "Landed: a cheaper structural classifier on x86-64".
STREAM_PARSING_BLOCK_FN stream_parsing_structural_classes
stream_parsing_classify_structural_block(
  const uint8_t *p, uint64_t in_string_carry, uint64_t ends_odd_carry
) {
  const __m256i v0 = _mm256_loadu_si256((const __m256i *)p);
  const __m256i v1 = _mm256_loadu_si256((const __m256i *)(p + 32));

  const __m256i backslash_byte = _mm256_set1_epi8('\\');
  const __m256i quote_byte = _mm256_set1_epi8('"');
  uint64_t backslash = stream_parsing_block_mask(
      _mm256_cmpeq_epi8(v0, backslash_byte), _mm256_cmpeq_epi8(v1, backslash_byte));
  uint64_t quote = stream_parsing_block_mask(
      _mm256_cmpeq_epi8(v0, quote_byte), _mm256_cmpeq_epi8(v1, quote_byte));
  quote &= ~stream_parsing_find_escaped(backslash, &ends_odd_carry);
  uint64_t in_string = stream_parsing_block_prefix_xor(quote) ^ in_string_carry;

  const __m256i ws_table = STREAM_PARSING_BLOCK_TABLE(stream_parsing_structural_ws_table);
  const __m256i separator_table =
      STREAM_PARSING_BLOCK_TABLE(stream_parsing_structural_separator_table);
  const __m256i bit5 = _mm256_set1_epi8(0x20);
  uint64_t whitespace = stream_parsing_block_mask(
      _mm256_cmpeq_epi8(v0, _mm256_shuffle_epi8(ws_table, v0)),
      _mm256_cmpeq_epi8(v1, _mm256_shuffle_epi8(ws_table, v1)));
  uint64_t separator = stream_parsing_block_mask(
      _mm256_cmpeq_epi8(_mm256_or_si256(v0, bit5), _mm256_shuffle_epi8(separator_table, v0)),
      _mm256_cmpeq_epi8(_mm256_or_si256(v1, bit5), _mm256_shuffle_epi8(separator_table, v1)));
  uint64_t control = stream_parsing_block_mask(
      stream_parsing_block_control(v0), stream_parsing_block_control(v1));

  uint64_t outer_whitespace = whitespace & ~in_string;
  stream_parsing_structural_classes out;
  out.starts = (~(in_string | whitespace | quote)) | (quote & in_string);
  out.quote = quote;
  out.backslash = backslash;
  out.scalar_end = whitespace | separator;
  out.in_string = (uint64_t)((int64_t)in_string >> 63);
  out.ends_odd = ends_odd_carry;
  out.needs_scalar = (control & in_string) != 0;
  out.non_ascii = (uint32_t)_mm256_movemask_epi8(_mm256_or_si256(v0, v1));
  out.ladder_block =
      (outer_whitespace == 0) | ((quote == 0) & ((outer_whitespace & (outer_whitespace << 1)) == 0));
  return out;
}

// MARK: - x86: base64 decoding
//
// Muła and Lemire's decoder ("Faster Base64 Encoding and Decoding Using AVX2 Instructions", 2018),
// as aklomp/base64 spells it: 32 characters, eight groups, a block. `lut_lo & lut_hi` is zero
// exactly for the alphabet's bytes, and `lut_roll` holds one offset per high nibble. `/` shares row
// 2 with `+`, so the compare's 0xFF moves its index down to row 1's offset.
//
// The mask is 0x2F, not 0x0F: `vpshufb` ignores bit 5 of an index, and the same constant is then
// `/` for the compare.
//
// One block an iteration: four with one validity branch were 8% faster on 1 MiB but 6-7% slower
// within L2, where every chunk of a streamed string lands. PROGRESSION.md, "`StreamBase64Data`".
typedef struct {
  __m256i lut_lo, lut_hi, lut_roll, mask_2f, pack_bytes, pack_lanes;
} stream_parsing_base64_avx2_constants;

// Returns 0, writing nothing, if any character is outside the alphabet. Stores 32 bytes for its 24.
static inline __attribute__((target("avx2"), always_inline)) int
stream_parsing_base64_block_avx2(const uint8_t *text_bytes, uint8_t *decoded,
                                 const stream_parsing_base64_avx2_constants *k) {
  const __m256i text = _mm256_loadu_si256((const __m256i *)text_bytes);
  const __m256i hi_nibbles = _mm256_and_si256(_mm256_srli_epi32(text, 4), k->mask_2f);
  const __m256i lo = _mm256_shuffle_epi8(k->lut_lo, _mm256_and_si256(text, k->mask_2f));
  const __m256i hi = _mm256_shuffle_epi8(k->lut_hi, hi_nibbles);
  if (!_mm256_testz_si256(lo, hi)) return 0;

  const __m256i roll = _mm256_shuffle_epi8(
      k->lut_roll, _mm256_add_epi8(_mm256_cmpeq_epi8(text, k->mask_2f), hi_nibbles));
  const __m256i sextets = _mm256_add_epi8(text, roll);
  const __m256i pairs = _mm256_maddubs_epi16(sextets, _mm256_set1_epi32(0x01400140));
  const __m256i triples = _mm256_madd_epi16(pairs, _mm256_set1_epi32(0x00011000));
  const __m256i packed =
      _mm256_permutevar8x32_epi32(_mm256_shuffle_epi8(triples, k->pack_bytes), k->pack_lanes);
  _mm256_storeu_si256((__m256i *)decoded, packed);
  return 1;
}

__attribute__((target("avx2"))) ptrdiff_t
stream_parsing_base64_decode_avx2(const void *source, ptrdiff_t groups, void *output) {
  const uint8_t *text_bytes = (const uint8_t *)source;
  uint8_t *decoded = (uint8_t *)output;
  stream_parsing_base64_avx2_constants k;
  k.lut_lo = _mm256_setr_epi8(
      0x15, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x13, 0x1A, 0x1B, 0x1B, 0x1B, 0x1A,
      0x15, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x13, 0x1A, 0x1B, 0x1B, 0x1B, 0x1A);
  k.lut_hi = _mm256_setr_epi8(
      0x10, 0x10, 0x01, 0x02, 0x04, 0x08, 0x04, 0x08, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10,
      0x10, 0x10, 0x01, 0x02, 0x04, 0x08, 0x04, 0x08, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10);
  // '/' + 16, '+' + 19, '0' + 4, 'A' - 65, 'P' - 65, 'a' - 71, 'p' - 71.
  k.lut_roll = _mm256_setr_epi8(
      0, 16, 19, 4, -65, -65, -71, -71, 0, 0, 0, 0, 0, 0, 0, 0,
      0, 16, 19, 4, -65, -65, -71, -71, 0, 0, 0, 0, 0, 0, 0, 0);
  k.mask_2f = _mm256_set1_epi8(0x2F);
  k.pack_bytes = _mm256_setr_epi8(
      2, 1, 0, 6, 5, 4, 10, 9, 8, 14, 13, 12, -1, -1, -1, -1,
      2, 1, 0, 6, 5, 4, 10, 9, 8, 14, 13, 12, -1, -1, -1, -1);
  // The last two dwords land past the block's 24 bytes and are overwritten. They repeat dword 6
  // because naming the zeros `pack_bytes` left (dwords 3 and 7) made Clang blend in a zero vector,
  // 7-9% slower at L1 sizes.
  k.pack_lanes = _mm256_setr_epi32(0, 1, 2, 4, 5, 6, 6, 6);

  ptrdiff_t group = 0;
  for (; group + 8 <= groups; group += 8) {
    if (!stream_parsing_base64_block_avx2(text_bytes + group * 4, decoded + group * 3, &k)) {
      return group;
    }
  }
  // One more block ending at the last group rewrites groups already decoded with the same bytes.
  // Its eight bytes past the 24 land inside the slack the contract asks for.
  if (group < groups && groups >= 8 &&
      stream_parsing_base64_block_avx2(text_bytes + (groups - 8) * 4, decoded + (groups - 8) * 3,
                                       &k)) {
    return groups;
  }
  return group;
}

// MARK: - x86: UUID decoding
//
// Adapted from swift-uuidv7's `uuidv7_decode`. One 32-byte load holds every digit but the last
// four, which replace the four hyphens once those are checked: broadcast as a 32-bit word, the
// tail's byte `p % 4` lands on hyphen `p` (8, 13, 18, 23). Digits are validated by nibble class
// (Muła's), where a zero AND is a character outside `0-9A-Fa-f`.

static const uint8_t stream_parsing_uuid_hyphen_mask[32] = {
  0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0, 0, 0, 0, 0xFF, 0, 0,
  0, 0, 0xFF, 0, 0, 0, 0, 0xFF, 0, 0, 0, 0, 0, 0, 0, 0
};

// Indexed by the high nibble: the offset from a character to its value ('0'-'9' 0xD0, 'A'-'F' 0xC9,
// 'a'-'f' 0xA9). Each is also its class bit set: 0x10 for digits, 0x80 for letters.
static const uint8_t stream_parsing_uuid_high_classes[16] = {0, 0, 0, 0xD0, 0xC9, 0, 0xA9};

// Indexed by the low nibble: 0 and 7-9 only digits, 1-6 digits or letters, 10-15 neither.
static const uint8_t stream_parsing_uuid_low_classes[16] = {
  0x10, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x10, 0x10, 0x10
};

// Lane 0 to digits 0-13 then 28-29 (string positions 8 and 13 hold them after the blend); lane 1 to
// digits 14-27 then 30-31.
static const uint8_t stream_parsing_uuid_gather[32] = {
  0, 1, 2, 3, 4, 5, 6, 7, 9, 10, 11, 12, 14, 15, 8, 13,
  0, 1, 3, 4, 5, 6, 8, 9, 10, 11, 12, 13, 14, 15, 2, 7
};

// The packed bytes come out as 0-6, 14, 7-13, 15.
static const uint8_t stream_parsing_uuid_reorder[16] = {
  0, 1, 2, 3, 4, 5, 6, 8, 9, 10, 11, 12, 13, 14, 7, 15
};

__attribute__((target("avx2"))) stream_parsing_uuid_words
stream_parsing_uuid_decode_avx2(const void *source) {
  const uint8_t *text = (const uint8_t *)source;
  const __m256i hyphen_mask = _mm256_loadu_si256((const __m256i *)stream_parsing_uuid_hyphen_mask);
  const __m256i hyphens = _mm256_and_si256(hyphen_mask, _mm256_set1_epi8('-'));

  uint32_t tail;
  memcpy(&tail, text + 32, 4);
  __m256i digits = _mm256_loadu_si256((const __m256i *)text);
  __m256i invalid = _mm256_andnot_si256(_mm256_cmpeq_epi8(digits, hyphens), hyphen_mask);
  digits = _mm256_blendv_epi8(digits, _mm256_set1_epi32((int)tail), hyphen_mask);

  const __m256i high_classes = _mm256_broadcastsi128_si256(
      _mm_loadu_si128((const __m128i *)stream_parsing_uuid_high_classes));
  const __m256i low_classes = _mm256_broadcastsi128_si256(
      _mm_loadu_si128((const __m128i *)stream_parsing_uuid_low_classes));
  const __m256i high_nibbles =
      _mm256_and_si256(_mm256_srli_epi16(digits, 4), _mm256_set1_epi8(0x0F));
  const __m256i offsets = _mm256_shuffle_epi8(high_classes, high_nibbles);
  // A byte with bit 7 set reads class 0 from the low table as well: `pshufb` zeroes that lane.
  const __m256i classes = _mm256_and_si256(offsets, _mm256_shuffle_epi8(low_classes, digits));
  invalid = _mm256_or_si256(invalid, _mm256_cmpeq_epi8(classes, _mm256_setzero_si256()));

  stream_parsing_uuid_words result = {0, 0, 0};
  if (_mm256_movemask_epi8(invalid) != 0) return result;

  const __m256i values = _mm256_shuffle_epi8(
      _mm256_add_epi8(digits, offsets),
      _mm256_loadu_si256((const __m256i *)stream_parsing_uuid_gather));
  const __m256i pairs = _mm256_maddubs_epi16(values, _mm256_set1_epi16(0x0110));
  const __m128i packed =
      _mm_packus_epi16(_mm256_castsi256_si128(pairs), _mm256_extracti128_si256(pairs, 1));
  const __m128i bytes =
      _mm_shuffle_epi8(packed, _mm_loadu_si128((const __m128i *)stream_parsing_uuid_reorder));
  result.first = (uint64_t)_mm_cvtsi128_si64(bytes);
  result.second = (uint64_t)_mm_extract_epi64(bytes, 1);
  result.valid = 1;
  return result;
}

// MARK: - x86: feature detection
//
// `cpuid` by hand, not `__builtin_cpu_supports`: that builtin needs compiler-runtime symbols the
// Windows toolchain does not link into a Swift package. `cpuid` needs no runtime.
#if defined(_MSC_VER) || defined(_WIN32)
#include <intrin.h>
static void stream_parsing_cpuid(int regs[4], int leaf, int subleaf) {
  __cpuidex(regs, leaf, subleaf);
}
#else
#include <cpuid.h>
static void stream_parsing_cpuid(int regs[4], int leaf, int subleaf) {
  __cpuid_count(leaf, subleaf, regs[0], regs[1], regs[2], regs[3]);
}
#endif

// `xgetbv` reports which register state the OS saves across a context switch: without XMM and YMM
// in XCR0 a register would lose its upper half at the first preemption. The target attribute makes
// the builtin legal to call; `cpuid` having reported OSXSAVE makes the instruction legal to
// execute.
#if __has_builtin(__builtin_ia32_xgetbv)
__attribute__((target("xsave"))) static unsigned long long stream_parsing_xcr0(void) {
  return (unsigned long long)__builtin_ia32_xgetbv(0);
}
#define STREAM_PARSING_HAS_XCR0 1
#endif

// `PROBED` tells a resolved cache with no tier from an unresolved one.
enum {
  STREAM_X86_PROBED = 1 << 0,
  STREAM_X86_AVX2 = 1 << 1,
  STREAM_X86_BLOCK_KERNELS = 1 << 2
};

// Racing threads all compute the same value, so no ordering is needed, but a plain `int` written
// from several threads would be a C11 data race. Relaxed costs nothing on x86.
static int stream_parsing_x86_features(void) {
  static STREAM_PARSING_ATOMIC_INT features = 0;
  int cached = STREAM_PARSING_RELAXED_LOAD(&features);
  if (__builtin_expect(cached == 0, 0)) {
    int avx2 = 0;
    int clmul = 0;
    int bmi = 0;
    int regs[4] = { 0, 0, 0, 0 };
    stream_parsing_cpuid(regs, 0, 0);
    if (regs[0] >= 7) {  // the AVX2 bit is in leaf 7, which has to exist
      stream_parsing_cpuid(regs, 1, 0);
      clmul = (regs[2] >> 1) & 1;    // ECX bit 1 = PCLMULQDQ
      const int osxsave = (regs[2] >> 27) & 1;
      const int avx = (regs[2] >> 28) & 1;
#if defined(STREAM_PARSING_HAS_XCR0)
      const int os_saves_ymm = osxsave && (stream_parsing_xcr0() & 0x6) == 0x6;
#else
      // No way to ask; OSXSAVE alone is the best available answer.
      const int os_saves_ymm = osxsave;
#endif
      if (avx && os_saves_ymm) {
        stream_parsing_cpuid(regs, 7, 0);
        avx2 = (regs[1] >> 5) & 1;  // EBX bit 5 = AVX2
        bmi = (regs[1] >> 3) & (regs[1] >> 8) & 1;  // EBX bits 3 and 8 = BMI1, BMI2
      }
    }
    cached = STREAM_X86_PROBED | (avx2 ? STREAM_X86_AVX2 : 0)
        | (avx2 && clmul && bmi ? STREAM_X86_BLOCK_KERNELS : 0);
    STREAM_PARSING_RELAXED_STORE(&features, cached);
  }
  return cached;
}

int stream_parsing_has_avx2(void) {
  return (stream_parsing_x86_features() & STREAM_X86_AVX2) != 0;
}

int stream_parsing_has_avx2_block_kernels(void) {
  return (stream_parsing_x86_features() & STREAM_X86_BLOCK_KERNELS) != 0;
}

// Contract in StreamParsingShims.h.
int stream_parsing_utf8_validate(const void *base, ptrdiff_t from, ptrdiff_t to) {
  const unsigned char *p = (const unsigned char *)base;
  ptrdiff_t count = to - from;
  if (count <= 0) return 1;

  // The block test sees a lead cut by the end of the run but never its missing continuation, so the
  // last three bytes are checked here. 0xC0, not 0x80: a run may legally end on a continuation
  // byte.
  if (p[to - 1] >= 0xC0) return 0;
  if (count >= 2 && p[to - 2] >= 0xE0) return 0;
  if (count >= 3 && p[to - 3] >= 0xF0) return 0;

  return stream_parsing_utf8_validate_avx2(p, from, to);
}

#endif  // __x86_64__
