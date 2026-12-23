// The x86-64 AVX2 tier, out of line.
//
// `immintrin.h` must not be reachable from the umbrella header: from a modular header it forces
// `_Builtin_intrinsics`, which some x86-64 SDKs cannot build. Nothing is lost -- every function
// here carries `target("avx2")`, which already bars inlining into a baseline caller.
#include "include/StreamParsingShims.h"

// MARK: - x86: the UTF-8 validator
//
// Keiser and Lemire's lookup kernel at 32 bytes a block with `vpshufb`; AVX2 or nothing. Never
// `always_inline`: force-inlining one into a baseline caller is a hard LLVM `report_fatal_error`.
#if defined(__x86_64__)

#include <immintrin.h>
#include <stddef.h>
#include <string.h>

// C11 atomics, for the feature cache near the bottom of the file only. A freestanding or
// pre-C11 toolchain that defines `__STDC_NO_ATOMICS__` keeps the plain `int` this used to be:
// the race is benign in practice on every x86 this compiles for, and losing the tier over a
// missing header would not be.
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

// Storage class included deliberately: these are file-static, and `static` has to sit
// alongside the target attribute rather than be spelled separately at each definition.
#define STREAM_PARSING_AVX2_FN static __attribute__((target("avx2")))

// The error-class bits, and the three nibble tables built from them. These are the Swift tables
// (`streamUTF8PreviousHighTable`, `streamUTF8PreviousLowTable`, `streamUTF8CurrentHighTable`)
// byte for byte, kept here so the loop can broadcast them once rather than take them as
// arguments the way the arm64 block shim does.
#define STREAM_UTF8_TOO_SHORT         (1 << 0)
#define STREAM_UTF8_TOO_LONG          (1 << 1)
#define STREAM_UTF8_OVERLONG_3        (1 << 2)
#define STREAM_UTF8_TOO_LARGE         (1 << 3)
#define STREAM_UTF8_SURROGATE         (1 << 4)
#define STREAM_UTF8_OVERLONG_2        (1 << 5)
#define STREAM_UTF8_TOO_LARGE_1000    (1 << 6)
#define STREAM_UTF8_OVERLONG_4        (1 << 6)
#define STREAM_UTF8_TWO_CONTINUATIONS (1 << 7)
#define STREAM_UTF8_CARRY \
  (STREAM_UTF8_TOO_SHORT | STREAM_UTF8_TOO_LONG | STREAM_UTF8_TWO_CONTINUATIONS)

// Indexed by the high nibble of the previous byte.
static const uint8_t stream_parsing_utf8_previous_high[16] = {
  STREAM_UTF8_TOO_LONG, STREAM_UTF8_TOO_LONG, STREAM_UTF8_TOO_LONG, STREAM_UTF8_TOO_LONG,
  STREAM_UTF8_TOO_LONG, STREAM_UTF8_TOO_LONG, STREAM_UTF8_TOO_LONG, STREAM_UTF8_TOO_LONG,
  STREAM_UTF8_TWO_CONTINUATIONS, STREAM_UTF8_TWO_CONTINUATIONS,
  STREAM_UTF8_TWO_CONTINUATIONS, STREAM_UTF8_TWO_CONTINUATIONS,
  STREAM_UTF8_TOO_SHORT | STREAM_UTF8_OVERLONG_2,
  STREAM_UTF8_TOO_SHORT,
  STREAM_UTF8_TOO_SHORT | STREAM_UTF8_OVERLONG_3 | STREAM_UTF8_SURROGATE,
  STREAM_UTF8_TOO_SHORT | STREAM_UTF8_TOO_LARGE | STREAM_UTF8_TOO_LARGE_1000
    | STREAM_UTF8_OVERLONG_4
};

// Indexed by the low nibble of the previous byte.
static const uint8_t stream_parsing_utf8_previous_low[16] = {
  STREAM_UTF8_CARRY | STREAM_UTF8_OVERLONG_3 | STREAM_UTF8_OVERLONG_2 | STREAM_UTF8_OVERLONG_4,
  STREAM_UTF8_CARRY | STREAM_UTF8_OVERLONG_2,
  STREAM_UTF8_CARRY,
  STREAM_UTF8_CARRY,
  STREAM_UTF8_CARRY | STREAM_UTF8_TOO_LARGE,
  STREAM_UTF8_CARRY | STREAM_UTF8_TOO_LARGE | STREAM_UTF8_TOO_LARGE_1000,
  STREAM_UTF8_CARRY | STREAM_UTF8_TOO_LARGE | STREAM_UTF8_TOO_LARGE_1000,
  STREAM_UTF8_CARRY | STREAM_UTF8_TOO_LARGE | STREAM_UTF8_TOO_LARGE_1000,
  STREAM_UTF8_CARRY | STREAM_UTF8_TOO_LARGE | STREAM_UTF8_TOO_LARGE_1000,
  STREAM_UTF8_CARRY | STREAM_UTF8_TOO_LARGE | STREAM_UTF8_TOO_LARGE_1000,
  STREAM_UTF8_CARRY | STREAM_UTF8_TOO_LARGE | STREAM_UTF8_TOO_LARGE_1000,
  STREAM_UTF8_CARRY | STREAM_UTF8_TOO_LARGE | STREAM_UTF8_TOO_LARGE_1000,
  STREAM_UTF8_CARRY | STREAM_UTF8_TOO_LARGE | STREAM_UTF8_TOO_LARGE_1000,
  STREAM_UTF8_CARRY | STREAM_UTF8_TOO_LARGE | STREAM_UTF8_TOO_LARGE_1000
    | STREAM_UTF8_SURROGATE,
  STREAM_UTF8_CARRY | STREAM_UTF8_TOO_LARGE | STREAM_UTF8_TOO_LARGE_1000,
  STREAM_UTF8_CARRY | STREAM_UTF8_TOO_LARGE | STREAM_UTF8_TOO_LARGE_1000
};

// Indexed by the high nibble of the current byte.
static const uint8_t stream_parsing_utf8_current_high[16] = {
  STREAM_UTF8_TOO_SHORT, STREAM_UTF8_TOO_SHORT, STREAM_UTF8_TOO_SHORT, STREAM_UTF8_TOO_SHORT,
  STREAM_UTF8_TOO_SHORT, STREAM_UTF8_TOO_SHORT, STREAM_UTF8_TOO_SHORT, STREAM_UTF8_TOO_SHORT,
  STREAM_UTF8_TOO_LONG | STREAM_UTF8_OVERLONG_2 | STREAM_UTF8_TWO_CONTINUATIONS
    | STREAM_UTF8_OVERLONG_3 | STREAM_UTF8_TOO_LARGE_1000 | STREAM_UTF8_OVERLONG_4,
  STREAM_UTF8_TOO_LONG | STREAM_UTF8_OVERLONG_2 | STREAM_UTF8_TWO_CONTINUATIONS
    | STREAM_UTF8_OVERLONG_3 | STREAM_UTF8_TOO_LARGE,
  STREAM_UTF8_TOO_LONG | STREAM_UTF8_OVERLONG_2 | STREAM_UTF8_TWO_CONTINUATIONS
    | STREAM_UTF8_SURROGATE | STREAM_UTF8_TOO_LARGE,
  STREAM_UTF8_TOO_LONG | STREAM_UTF8_OVERLONG_2 | STREAM_UTF8_TWO_CONTINUATIONS
    | STREAM_UTF8_SURROGATE | STREAM_UTF8_TOO_LARGE,
  STREAM_UTF8_TOO_SHORT, STREAM_UTF8_TOO_SHORT, STREAM_UTF8_TOO_SHORT, STREAM_UTF8_TOO_SHORT
};

// Nonzero lanes are errors: the three nibble lookups ANDed (Keiser and Lemire's special cases),
// XORed with 0x80 where a continuation is required by a three byte lead two back or a four byte
// lead three back.
STREAM_PARSING_AVX2_FN __m256i
stream_parsing_utf8_errors(__m256i current, __m256i previous1, __m256i previous2,
                           __m256i previous3, __m256i ph, __m256i pl, __m256i ch) {
  const __m256i nibble = _mm256_set1_epi8(0x0F);
  __m256i special = _mm256_and_si256(
      _mm256_and_si256(
          _mm256_shuffle_epi8(ph, _mm256_and_si256(_mm256_srli_epi16(previous1, 4), nibble)),
          _mm256_shuffle_epi8(pl, _mm256_and_si256(previous1, nibble))),
      _mm256_shuffle_epi8(ch, _mm256_and_si256(_mm256_srli_epi16(current, 4), nibble)));
  __m256i third = _mm256_subs_epu8(previous2, _mm256_set1_epi8((char)(0xE0 - 0x80)));
  __m256i fourth = _mm256_subs_epu8(previous3, _mm256_set1_epi8((char)(0xF0 - 0x80)));
  __m256i must_continue =
      _mm256_and_si256(_mm256_or_si256(third, fourth), _mm256_set1_epi8((char)0x80));
  return _mm256_xor_si256(special, must_continue);
}

// The block at `q`, its "previous byte" views read from memory too: overlapping unaligned loads
// rather than lane shifts off a carried block, because they issue on the load ports, where a shift
// would compete with the lookups for the one shuffle port. The arm64 shim measures the same choice.
#define STREAM_PARSING_UTF8_BLOCK(q)                                         \
  stream_parsing_utf8_errors(_mm256_loadu_si256((const __m256i *)(q)),       \
                             _mm256_loadu_si256((const __m256i *)((q) - 1)), \
                             _mm256_loadu_si256((const __m256i *)((q) - 2)), \
                             _mm256_loadu_si256((const __m256i *)((q) - 3)), ph, pl, ch)

// 35 zeros, then 32 ones: a window on it keeps the last lanes of a register.
static const uint8_t stream_parsing_utf8_run_mask[35 + 32] = {
  [35] = 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
  0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
  0xFF
};

// The 32 bytes ending `back` before `end`, the end of a run `count` bytes long, with those ahead of
// the run read as zero, which is ASCII.
STREAM_PARSING_AVX2_FN __m256i
stream_parsing_utf8_short_run(const unsigned char *end, ptrdiff_t count, ptrdiff_t back) {
  return _mm256_and_si256(
      _mm256_loadu_si256((const __m256i *)(end - 32 - back)),
      _mm256_loadu_si256((const __m256i *)(stream_parsing_utf8_run_mask + 3 + count - back)));
}

// No byte goes through memory, as in the arm64 validator: a run shorter than a block is the 32
// bytes ending at `to` with the lanes ahead of `from` cleared; a longer one starts with a block
// whose views are shifted in from zero and ends with the 32 bytes ending at `to`, overlapping
// bytes already checked. The errors are ORed and reduced once. Nothing outside `[0, to)` is read.
// Assembling the first block and the tail in a zeroed stack scratch, as this used to, was a
// variable-length `memcpy` call each, and the four overlapping 32-byte loads behind it spanned its
// stores, so none of them could be forwarded.
STREAM_PARSING_AVX2_FN int
stream_parsing_utf8_validate_avx2(const unsigned char *p, ptrdiff_t from, ptrdiff_t to) {
  const ptrdiff_t count = to - from;
  const __m256i ph =
      _mm256_broadcastsi128_si256(_mm_loadu_si128((const __m128i *)stream_parsing_utf8_previous_high));
  const __m256i pl =
      _mm256_broadcastsi128_si256(_mm_loadu_si128((const __m128i *)stream_parsing_utf8_previous_low));
  const __m256i ch =
      _mm256_broadcastsi128_si256(_mm_loadu_si128((const __m128i *)stream_parsing_utf8_current_high));

  if (count < 32) {
    unsigned char scratch[35 + 32];
    const unsigned char *end = p + to;
    if (__builtin_expect(to < 35, 0)) {
      // The run sits within the first bytes of its buffer: there are not 35 behind `to` to load.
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
  // Two independent blocks an iteration.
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
// The escalation tier behind `streamStringRun`; Swift scans the first two 16-byte blocks inline, so
// a run reaching here is long. `containsNonASCII` must stay exact: an ASCII run skips validation.
__attribute__((target("avx2"))) ptrdiff_t
stream_parsing_string_run_avx2(const void *base, ptrdiff_t from, ptrdiff_t to,
                               int *out_non_ascii) {
  const unsigned char *p = (const unsigned char *)base;
  const __m256i quote = _mm256_set1_epi8('"');
  const __m256i escape = _mm256_set1_epi8('\\');
  const __m256i control = _mm256_set1_epi8(0x1F);
  __m256i seen = _mm256_setzero_si256();  // OR of every byte scanned in full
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

  // At most 31 bytes, and only where a chunk ends inside a run.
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
// The two NEON kernels in StreamParsingShims.h restated for AVX2: the skip classifier bit for bit,
// the structural one with a cheaper verdict on malformed bytes (at the kernel). `vpshufb` zeroes
// any lane whose index byte has its high bit set, so the low-nibble tables take the raw byte.
#define STREAM_PARSING_BLOCK_FN __attribute__((target("avx2,bmi,bmi2,pclmul")))

// A 16-entry table in both 128-bit halves. From a `static const` array, as the validator's are,
// so the table is one `vbroadcasti128` from read-only data rather than a 32-byte literal.
#define STREAM_PARSING_BLOCK_TABLE(table) \
  _mm256_broadcastsi128_si256(_mm_loadu_si128((const __m128i *)(table)))

// One bit per byte of the 64-byte block, ascending: the low register's 32 lanes, then the high
// register's.
STREAM_PARSING_BLOCK_FN static inline uint64_t
stream_parsing_block_mask(__m256i low, __m256i high) {
  return (uint64_t)(uint32_t)_mm256_movemask_epi8(low)
      | ((uint64_t)(uint32_t)_mm256_movemask_epi8(high) << 32);
}

// Bit i becomes the XOR of bits 0...i: one carryless multiply by all ones.
STREAM_PARSING_BLOCK_FN static inline uint64_t
stream_parsing_block_prefix_xor(uint64_t bitmask) {
  __m128i product = _mm_clmulepi64_si128(
      _mm_cvtsi64_si128((long long)bitmask), _mm_set1_epi8((char)0xFF), 0);
  return (uint64_t)_mm_cvtsi128_si64(product);
}

// Lanes holding a byte below 0x20. Unsigned: `vpcmpgtb` is signed and would count every byte
// >= 0x80 as "below", which inside a string is a valid UTF-8 byte, not a control byte.
STREAM_PARSING_BLOCK_FN static inline __m256i
stream_parsing_block_control(__m256i v) {
  return _mm256_cmpeq_epi8(_mm256_min_epu8(v, _mm256_set1_epi8(0x1F)), v);
}

// Whether any byte of the block is below 0x20, for the in-string early outs: one reduction over
// the pair instead of a movemask per register.
STREAM_PARSING_BLOCK_FN static inline uint32_t
stream_parsing_block_any_control(__m256i v0, __m256i v1) {
  return _mm256_movemask_epi8(stream_parsing_block_control(_mm256_min_epu8(v0, v1))) != 0;
}

// The skip classifier's tables: StreamParsingShims.h documents the encoding (bits 0...6 accepted
// by row, bit 7 the bracket rectangle). Byte for byte the NEON kernel's.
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
  // The high bit of every byte is what `vpmovmskb` reads, so "any byte >= 0x80" is one OR and
  // one movemask -- NEON needs a `umaxv` reduction for it.
  out.non_ascii = _mm256_movemask_epi8(_mm256_or_si256(v0, v1)) != 0;

  // Edge to edge inside a string: no brackets by construction, only the control test.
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

  // Raw-byte index into the low table (see the section comment); masked high nibble into the
  // high one.
  __m256i c0 = _mm256_and_si256(
      _mm256_shuffle_epi8(lo_table, v0),
      _mm256_shuffle_epi8(hi_table, _mm256_and_si256(_mm256_srli_epi16(v0, 4), low_nibble)));
  __m256i c1 = _mm256_and_si256(
      _mm256_shuffle_epi8(lo_table, v1),
      _mm256_shuffle_epi8(hi_table, _mm256_and_si256(_mm256_srli_epi16(v1, 4), low_nibble)));

  uint64_t unaccepted = stream_parsing_block_mask(
      _mm256_cmpeq_epi8(_mm256_and_si256(c0, accepted_bits), zero),
      _mm256_cmpeq_epi8(_mm256_and_si256(c1, accepted_bits), zero));
  // The bracket class is bit 7, and bit 7 is the bit `vpmovmskb` reads: the brackets are the
  // class vectors' own movemask, no test against a splat.
  uint64_t brackets = stream_parsing_block_mask(c0, c1);
  uint64_t control = stream_parsing_block_mask(
      stream_parsing_block_control(v0), stream_parsing_block_control(v1));

  out.brackets = brackets & ~in_string;
  out.needs_scalar = ((control & in_string) | (unaccepted & ~in_string)) != 0;
  return out;
}

// One block on its own, for the tests and the trace recorder; the parser takes the loop below.
STREAM_PARSING_BLOCK_FN stream_parsing_skip_classes
stream_parsing_classify_skip_block(
  const uint8_t *p, uint64_t in_string_carry, uint64_t ends_odd_carry
) {
  return stream_parsing_skip_block_classes(p, in_string_carry, ends_odd_carry);
}

// `JSONParser.consumeSkipBlocks`' loop. In Swift it was a call per block, which rebuilt the
// kernel's ten constants, returned its answer through memory and cleared the upper halves each
// time; here they stay in registers, and the per-bracket shifts are BMI2's. It handles what a
// valid document has -- blocks accepted, brackets that match, UTF-8 that is well formed -- and
// stops at anything else with the state of the byte it stopped at, for the Swift side to settle.
STREAM_PARSING_BLOCK_FN stream_parsing_skip_stop
stream_parsing_skip_blocks_avx2(const uint8_t *base, ptrdiff_t to, ptrdiff_t end_depth,
                                stream_parsing_skip_state *state) {
  ptrdiff_t p = state->position;
  ptrdiff_t depth = state->depth;
  uint64_t containers = state->containers;
  uint64_t in_string = 0;
  uint64_t ends_odd = 0;
  ptrdiff_t validate_from = -1;
  stream_parsing_skip_stop stop = STREAM_PARSING_SKIP_HANDOVER;

  for (; p + 64 <= to; p += 64) {
    const stream_parsing_skip_classes classes =
        stream_parsing_skip_block_classes(base + p, in_string, ends_odd);
    if (__builtin_expect(classes.needs_scalar != 0, 0)) break;

    if (classes.non_ascii != 0) {
      if (validate_from < 0) validate_from = p;
    } else if (validate_from >= 0) {
      if (!stream_parsing_utf8_validate(base, validate_from, p)) {
        stop = STREAM_PARSING_SKIP_INVALID;
        break;
      }
      validate_from = -1;
    }

    for (uint64_t brackets = classes.brackets; brackets != 0; brackets &= brackets - 1) {
      const ptrdiff_t at = p + (ptrdiff_t)__builtin_ctzll(brackets);
      const uint8_t byte = base[at];
      // The byte spells its kind: openers carry bit 1, braces bit 5.
      const uint64_t object = (byte >> 5) & 1;
      if (byte & 0x02) {
        if (__builtin_expect(depth >= 64, 0)) {
          p = at;
          stop = STREAM_PARSING_SKIP_BRACKET;
          goto done;
        }
        containers = (containers & ~(1ULL << depth)) | (object << depth);
        depth += 1;
      } else {
        if (depth - 1 == end_depth || __builtin_expect(depth <= 0, 0)
            || __builtin_expect(((containers >> (depth - 1)) & 1) != object, 0)) {
          p = at;
          stop = STREAM_PARSING_SKIP_BRACKET;
          goto done;
        }
        depth -= 1;
      }
    }

    in_string = classes.in_string;
    ends_odd = classes.ends_odd;
  }

done:
  state->position = p;
  state->depth = depth;
  state->containers = containers;
  state->validate_from = validate_from;
  state->in_string = in_string;
  state->ends_odd = ends_odd;
  return stop;
}

// The structural classifier's two tables, each naming for a low nibble the one byte of its class a
// lane could be, so a lookup and one compare against the byte answer the class (simdjson's spelling).
// Fillers must differ from every byte that indexes them. `vpshufb` reads zero for a byte >= 0x80,
// which equals no such byte.
//
// Separators are compared with bit 5 set, which folds `[` and `]` onto `{` and `}`. `:` rides along
// (as `[` and `{` do in the NEON kernel's), and so do form feed and 0x1A, which bit 5 turns into `,`
// and `:`: a number in front of any of the three ends there and the walk rejects the byte after it,
// at the offset and for the reason the scalar ladder does.
static const uint8_t stream_parsing_structural_ws_table[16] = {
  0x20, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
  0xFF, 0x09, 0x0A, 0xFF, 0xFF, 0x0D, 0xFF, 0x00
};
static const uint8_t stream_parsing_structural_separator_table[16] = {
  0, 0, 0, 0, 0, 0, 0, 0, 0, 0, ':', '{', ',', '}', 0, 0
};

// Not the NEON kernel's table for table: that one classifies every byte into eight sets so that it
// can also decline a block with a byte outside every string that starts no token. This one leaves
// such a byte in `starts`, where the walk meets it in order, in a state whose arm rejects it as the
// ladder would. What that saves is a lane's two 16-entry lookups and a movemask pair; `vpmovmskb`
// and the compares in front of it share two ports, and they are what bounds the kernel.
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
// as aklomp/base64 spells it: 32 characters, eight groups, a block.
//
// Validation: a byte's class is `lut_lo[low nibble] & lut_hi[high nibble]`, zero exactly for the
// 64 alphabet bytes. `lut_hi` gives each high-nibble row one bit (2 -> 0x01, 3 -> 0x02, 4 and 6 ->
// 0x04, 5 and 7 -> 0x08, every other row 0x10), and `lut_lo` sets a row's bit on the low nibbles
// that row does not accept: row 2 accepts B and F (`+`, `/`), row 3 0-9, rows 4 and 6 1-F, rows 5
// and 7 0-A. Every low nibble carries 0x10, so control bytes, `=` (row 3, D) and every byte >= 0x80
// are rejected.
//
// Translation: a sextet is its character plus one offset per high nibble (`lut_roll`), save `/`,
// which shares row 2 with `+` and takes row 1's offset instead: `(byte == '/')` is 0xFF there,
// which the add turns into an index one lower.
//
// Packing: `vpmaddubsw` joins each pair of sextets into 12 bits and `vpmaddwd` each pair of those
// into 24, big-endian within a little-endian dword; `vpshufb` reverses each dword's three bytes and
// packs four dwords per 128-bit half, and `vpermd` closes the gap between the halves.
//
// One shared mask, 0x2F: `vpshufb` reads only bits 0-3 and 7 of an index, so masking with 0x2F
// rather than 0x0F leaves bit 5 to be ignored, and the same constant is `/` for the compare. The
// shift is 32-bit (there is no 8-bit one), so a byte's high-nibble index also holds bits from the
// byte above it, in bits 4-7 -- of which the mask keeps bit 5, ignored too.
//
// Measured against the four-table scalar loop (C, i7-10710U): 5.6-5.8x on 12 and 96 KB decoded,
// 4.5x on 1 MiB. Four blocks an iteration with one validity branch: 8% faster on 1 MiB, 6-7% slower
// within L2, where every chunk of a streamed string lands; kept to one. PROGRESSION.md,
// "`StreamBase64Data`", has the table.
// The tables and shuffles, built once per call and passed to every block.
typedef struct {
  __m256i lut_lo, lut_hi, lut_roll, mask_2f, pack_bytes, pack_lanes;
} stream_parsing_base64_avx2_constants;

// One block: 32 characters to 24 bytes stored as 32, or 0, writing nothing, if any character is
// outside the alphabet. Inlined into the kernel below, which shares its target.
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
  // The last two dwords are the eight bytes past the block's 24, which the next block overwrites.
  // Dwords 3 and 7 are the zeros `pack_bytes` left; naming them made Clang blend in a zero vector
  // to match (one more instruction a block, 7-9% at L1 sizes), so these repeat dword 6 instead.
  k.pack_lanes = _mm256_setr_epi32(0, 1, 2, 4, 5, 6, 6, 6);

  ptrdiff_t group = 0;
  for (; group + 8 <= groups; group += 8) {
    if (!stream_parsing_base64_block_avx2(text_bytes + group * 4, decoded + group * 3, &k)) {
      return group;
    }
  }
  // Fewer than eight left: one more block ending at the last group, overlapping groups already
  // decoded, which it rewrites with the same bytes. Its eight bytes past the 24 land past the last
  // group, inside the slack the contract already asks for.
  if (group < groups && groups >= 8 &&
      stream_parsing_base64_block_avx2(text_bytes + (groups - 8) * 4, decoded + (groups - 8) * 3,
                                       &k)) {
    return groups;
  }
  return group;
}

// MARK: - x86: UUID decoding
//
// `StreamUUIDPartial`'s whole-string decode, adapted from swift-uuidv7's `uuidv7_decode`. One
// 32-byte load holds every digit but the last four, which replace the four hyphens once those are
// checked: broadcast as a 32-bit word, the tail's byte `p % 4` lands on hyphen `p` (8, 13, 18, 23).
// Validation is a nibble classification (Muła's): the high nibble picks a class and the offset that
// turns the character into its value, the low nibble a mask of the classes it may belong to, and a
// zero AND is a character outside `0-9A-Fa-f`. An in-lane shuffle orders each lane's digits, so
// `maddubs` with (16, 1) packs pairs and one 16-byte shuffle restores byte order.

static const uint8_t stream_parsing_uuid_hyphen_mask[32] = {
  0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0, 0, 0, 0, 0xFF, 0, 0,
  0, 0, 0xFF, 0, 0, 0, 0, 0xFF, 0, 0, 0, 0, 0, 0, 0, 0
};

// Indexed by the high nibble: '0'-'9' (0x3_) adds 0xD0, 'A'-'F' (0x4_) 0xC9, 'a'-'f' (0x6_) 0xA9.
// Each is also its class bit set: 0x10 for digits, 0x80 for letters.
static const uint8_t stream_parsing_uuid_high_classes[16] = {0, 0, 0, 0xD0, 0xC9, 0, 0xA9};

// Indexed by the low nibble: 0 and 7-9 only digits, 1-6 digits or letters, 10-15 neither.
static const uint8_t stream_parsing_uuid_low_classes[16] = {
  0x10, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x10, 0x10, 0x10
};

// Lane 0 to digits 0-13 then 28-29 (string positions 8 and 13 hold them after the blend); lane 1
// to digits 14-27 then 30-31.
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

// `xgetbv` reports which register state the *OS* has agreed to save across a context switch: without
// XMM and YMM in XCR0 a `vmovdqu` would lose its upper half at the first preemption. The target
// attribute is what makes the builtin legal to call (the feature is not on for the file); `cpuid`
// having already reported OSXSAVE is what makes the instruction legal to execute.
#if __has_builtin(__builtin_ia32_xgetbv)
__attribute__((target("xsave"))) static unsigned long long stream_parsing_xcr0(void) {
  return (unsigned long long)__builtin_ia32_xgetbv(0);
}
#define STREAM_PARSING_HAS_XCR0 1
#endif

// The feature word both probes below read: `PROBED` once resolved, plus one bit per tier.
enum {
  STREAM_X86_PROBED = 1 << 0,
  STREAM_X86_AVX2 = 1 << 1,
  STREAM_X86_BLOCK_KERNELS = 1 << 2
};

// Resolved on first use and cached; every later call is a relaxed load and a predicted branch.
// `_Atomic` relaxed rather than a plain `int`: racing threads all compute the same value, so no
// ordering is needed, but a plain object written from several threads is a C11 data race -- and a
// load the compiler may split or repeat. Relaxed costs nothing on x86 (a plain `mov` either way).
static int stream_parsing_x86_features(void) {
  static STREAM_PARSING_ATOMIC_INT features = 0;
  int cached = STREAM_PARSING_RELAXED_LOAD(&features);
  if (__builtin_expect(cached == 0, 0)) {
    int avx2 = 0;
    int clmul = 0;
    int popcnt = 0;
    int bmi = 0;
    int regs[4] = { 0, 0, 0, 0 };
    stream_parsing_cpuid(regs, 0, 0);
    if (regs[0] >= 7) {  // leaf 7, where the AVX2 bit lives, has to exist at all
      stream_parsing_cpuid(regs, 1, 0);
      clmul = (regs[2] >> 1) & 1;    // ECX bit 1 = PCLMULQDQ
      popcnt = (regs[2] >> 23) & 1;  // ECX bit 23 = POPCNT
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
        | (avx2 && clmul && popcnt && bmi ? STREAM_X86_BLOCK_KERNELS : 0);
    // Racy by design: every thread computes the same value, so the last writer wins with nothing
    // to order against. See the note on the declaration for why it is still spelled atomically.
    STREAM_PARSING_RELAXED_STORE(&features, cached);
  }
  return cached;
}

// Whether the validator and string-scanner kernels above may be called at all. Read once per
// run from an out-of-line Swift function, never from an inlined scan loop.
int stream_parsing_has_avx2(void) {
  return (stream_parsing_x86_features() & STREAM_X86_AVX2) != 0;
}

// Whether the block classifiers and the unescape kernel (Unescape.c) may be called. Read once per
// parser, into `JSONParser`'s own flags, never per block.
int stream_parsing_has_avx2_block_kernels(void) {
  return (stream_parsing_x86_features() & STREAM_X86_BLOCK_KERNELS) != 0;
}

// 1 = valid, 0 = invalid. `from`/`to` bound the run; nothing before `from` is part of a sequence and
// no sequence may run past `to`, matching `streamValidateUTF8Scalar`. `ptrdiff_t` not `long`:
// `long` is 32 bits on Windows. Precondition: `stream_parsing_has_avx2()`.
int stream_parsing_utf8_validate(const void *base, ptrdiff_t from, ptrdiff_t to) {
  const unsigned char *p = (const unsigned char *)base;
  ptrdiff_t count = to - from;
  if (count <= 0) return 1;

  // A sequence cut by the end of the run: the block test sees the lead and never the missing
  // continuation, so the last three bytes are checked against what may legally sit there. Identical
  // to `streamValidateUTF8Scalar`'s prologue. 0xC0, not 0x80: a run may legally end on a
  // continuation byte; what cannot sit there is a lead whose continuations the run does not contain.
  if (p[to - 1] >= 0xC0) return 0;
  if (count >= 2 && p[to - 2] >= 0xE0) return 0;
  if (count >= 3 && p[to - 3] >= 0xF0) return 0;

  return stream_parsing_utf8_validate_avx2(p, from, to);
}

#endif  // __x86_64__
