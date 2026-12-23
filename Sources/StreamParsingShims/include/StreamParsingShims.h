#ifndef STREAM_PARSING_SHIMS_H
#define STREAM_PARSING_SHIMS_H

#include <stdint.h>

#define STREAM_PARSING_SIMD_SHIM static inline __attribute__((always_inline))

// MARK: - simdjson stage 1's two bit algorithms
//
// Shared by the block classifiers below (and their AVX2 twins). They live in the header because
// the NEON classifiers are inlined into Swift.

// Escaped non-backslash positions: for every bit where `bs_bits` is 0, bit i is set iff byte i
// follows an odd-length backslash run. `prev_ends_odd` carries "the previous block ended inside
// an odd run" in and out. Callers only mask disjoint characters (`quote &= ~...`), so backslash
// positions in the returned word need not be cleared (saves one `bic` / `eor`).
//
// Uses simdjson's `code`-based subtraction mask: for each contiguous run `[k, k+L)` in
// `potential = bs_bits & ~prev`, `(((potential << 1) | odd_bits) - potential) ^ odd_bits` sets
// bit `k+L` iff `L` is odd (and marks unescaped backslashes inside the run, so bit 63 of
// `code & potential` is the next block's `ends_odd` carry). Four GP instructions when
// `prev_ends_odd == 0` (the structural block classifier) and eight when live (skip classifier),
// down from twelve and fifteen.
static inline uint64_t stream_parsing_find_escaped(uint64_t bs_bits, uint64_t *prev_ends_odd) {
  const uint64_t odd_bits = 0xAAAAAAAAAAAAAAAAULL;
  uint64_t prev = *prev_ends_odd;
  uint64_t potential = bs_bits & ~prev;
  uint64_t code = (((potential << 1) | odd_bits) - potential) ^ odd_bits;
  *prev_ends_odd = (code & potential) >> 63;
  return code | prev;
}

// MARK: - The block classifiers' results
//
// What the two 64-byte block classifiers hand back, shared by the NEON kernels below (inlined
// into Swift) and AVX2.c's out-of-line ones. The Swift walks read the same fields either way.

// The skip scanner's classes (`stream_parsing_classify_skip_block`).
typedef struct {
  // '{', '[', '}' and ']' outside any string: one bit per byte, ascending. Read only when
  // `needs_scalar` is zero.
  uint64_t brackets;
  // Carry out: all ones if the byte after this block lies inside a string, zero otherwise.
  uint64_t in_string;
  // Carry out: 1 if this block ends inside an odd-length backslash run, so the byte after it is
  // an escape selector.
  uint64_t ends_odd;
  // Nonzero: the block holds a byte the wide path will not judge -- a control byte inside a
  // string, or, outside one, any byte the scalar switch does not accept (which covers every
  // non-ASCII byte and every stray backslash). The caller re-reads the block from its first byte
  // with the scalar loop, which reports whatever it finds, at the offset it finds it.
  uint32_t needs_scalar;
  // Nonzero: the block holds a byte >= 0x80. With `needs_scalar` zero every such byte is inside a
  // string, which is exactly the region the caller must still validate as UTF-8.
  uint32_t non_ascii;
} stream_parsing_skip_classes;

// The structural run's classes (`stream_parsing_classify_structural_block`).
typedef struct {
  // Token start candidates, one bit per byte, ascending. Read only when `needs_scalar` is zero.
  uint64_t starts;
  // Unescaped `"`, one bit per byte: the opening and closing quote of every string in the block.
  // Escaped quotes are removed (`find_escaped`), so the first set bit above an opening quote is
  // that string's closing quote.
  uint64_t quote;
  // Every `\` byte, escaped or not. The walk tests this over a string's extent: a string with no
  // backslash between its quotes is emitted in place, one with any goes to the escape decoder.
  uint64_t backslash;
  // Every byte that ends a number in a valid document: whitespace, `,` and the four brackets
  // (`[` and `{` ride along on the bracket class bit; they cost nothing and end nothing valid).
  // Not masked by `in_string`: the walk reads it only above a number's first byte, which is
  // outside every string, and the first set bit there is the number's end. The set is disjoint
  // from the number class, so that extent is never shorter than `streamNumberRunEnd`'s; where it
  // is longer the token is malformed (`12abc`), the whole-token parse rejects it, and the walk
  // hands the token back to the scalar loop, which reports it as it always has. On x86-64 `:`, form
  // feed and 0x1A are in the set too: none is valid after a number, and the walk rejects each there.
  uint64_t scalar_end;
  // Carry out: all ones if the byte after this block lies inside a string, zero otherwise.
  uint64_t in_string;
  // Carry out: 1 if this block ends inside an odd-length backslash run.
  uint64_t ends_odd;
  // Nonzero: the block holds a byte the wide path will not judge -- a control byte inside a
  // string, or, outside one, any byte the scalar ladder does not accept (every non-ASCII byte and
  // every stray backslash included). The caller re-reads the block from its first byte with the
  // scalar loop, which reports whatever it finds, at the offset it finds it. On x86-64 only the
  // first of the two: a byte no token starts with stays in `starts`, and the walk rejects it there.
  uint32_t needs_scalar;
  // Nonzero: the block holds a byte >= 0x80. With `needs_scalar` zero every such byte is inside a
  // string (or, on x86-64, stops the walk), so this is the caller's `containsNonASCII` for the strings it emits; the validator
  // then runs each string's own extent and reports at the byte it finds, as the scalar path does.
  uint32_t non_ascii;
  // Nonzero: the block is the scalar ladder's -- it holds nothing the walk buys. The walk replaces
  // two of the ladder's scans, whitespace runs and string extents, so that is a block with no
  // whitespace outside a string at all, or with no string and no whitespace *run* outside one (a
  // lone separator space, as in `[1.5, 2.5]`, the ladder takes in its stride; measured: Mesh, all
  // numbers and one-byte runs, -7.0% raw / -10.6% typed in the walk). A function of these 64
  // bytes alone. Whitespace inside a string is excluded: the walk's cursor skips it anyway.
  // Computed here rather than handed out as masks: a flag beats more 64-bit fields in the struct.
  uint32_t ladder_block;
} stream_parsing_structural_classes;

// A UUID string decoded by `stream_parsing_uuid_decode_neon` / `_avx2`: its sixteen bytes in
// string order, as two words loaded from memory (so `first` holds bytes 0-7, little-endian on
// both architectures), and whether all 36 characters were well formed. At 24 bytes it is returned
// through memory by the out-of-line AVX2 kernel (one store and reload); the NEON one is inlined.
typedef struct {
  uint64_t first;
  uint64_t second;
  uint32_t valid;
} stream_parsing_uuid_words;

// The one SIMD operation Swift's SIMD API cannot express: a byte table lookup, `tbl` on arm64.
// The `ext_vector_type` signature imports as `SIMD16<UInt8>`, and `static inline` folds the call
// into the Swift caller. `#if arch(arm64)` selects this over the validator's portable path.
#if defined(__aarch64__) && defined(__ARM_NEON)
#include <arm_neon.h>

typedef uint8_t stream_parsing_u8x16 __attribute__((ext_vector_type(16)));

STREAM_PARSING_SIMD_SHIM stream_parsing_u8x16
stream_parsing_tbl1q_u8(stream_parsing_u8x16 table, stream_parsing_u8x16 indices) {
  return (stream_parsing_u8x16)vqtbl1q_u8((uint8x16_t)table, (uint8x16_t)indices);
}

// The UTF-8 validator's block kernel, whole: three nibble table lookups ANDed (Keiser and Lemire's
// special cases), XORed with 0x80 where a three or four byte lead requires a continuation; nonzero
// lanes are errors. The three "previous byte" views are the caller's: in the run loop, unaligned
// loads at i-1/2/3; for a block with nothing before it, `ext` against zero (below).
// Measured: composed in Swift 2.6x slower, `ext`-shifted views in the run loop 10% slower; keep
// the C kernel.
STREAM_PARSING_SIMD_SHIM stream_parsing_u8x16
stream_parsing_utf8_block_errors(stream_parsing_u8x16 current_block,
                                 stream_parsing_u8x16 previous1_block,
                                 stream_parsing_u8x16 previous2_block,
                                 stream_parsing_u8x16 previous3_block,
                                 stream_parsing_u8x16 previous_high_table,
                                 stream_parsing_u8x16 previous_low_table,
                                 stream_parsing_u8x16 current_high_table) {
  uint8x16_t current = (uint8x16_t)current_block;
  uint8x16_t previous1 = (uint8x16_t)previous1_block;
  uint8x16_t previous2 = (uint8x16_t)previous2_block;
  uint8x16_t previous3 = (uint8x16_t)previous3_block;
  uint8x16_t special = vandq_u8(
      vandq_u8(vqtbl1q_u8((uint8x16_t)previous_high_table, vshrq_n_u8(previous1, 4)),
               vqtbl1q_u8((uint8x16_t)previous_low_table, vandq_u8(previous1, vdupq_n_u8(0x0F)))),
      vqtbl1q_u8((uint8x16_t)current_high_table, vshrq_n_u8(current, 4)));
  uint8x16_t third = vqsubq_u8(previous2, vdupq_n_u8(0xE0 - 0x80));
  uint8x16_t fourth = vqsubq_u8(previous3, vdupq_n_u8(0xF0 - 0x80));
  uint8x16_t must_continue = vandq_u8(vorrq_u8(third, fourth), vdupq_n_u8(0x80));
  return (stream_parsing_u8x16)veorq_u8(special, must_continue);
}

// The block kernel for a block with nothing before it: the three "previous byte" views are the
// block itself shifted in from a zero vector (`ext`), so lanes ahead of the block read as ASCII --
// the same thing a zero-padded scratch said, without the bytes going through memory.
STREAM_PARSING_SIMD_SHIM uint8x16_t
stream_parsing_utf8_first_block_errors(uint8x16_t current, uint8x16_t previous_high_table,
                                       uint8x16_t previous_low_table,
                                       uint8x16_t current_high_table) {
  const uint8x16_t zero = vdupq_n_u8(0);
  return (uint8x16_t)stream_parsing_utf8_block_errors(
      (stream_parsing_u8x16)current, (stream_parsing_u8x16)vextq_u8(zero, current, 15),
      (stream_parsing_u8x16)vextq_u8(zero, current, 14),
      (stream_parsing_u8x16)vextq_u8(zero, current, 13),
      (stream_parsing_u8x16)previous_high_table, (stream_parsing_u8x16)previous_low_table,
      (stream_parsing_u8x16)current_high_table);
}

// The bytes `s[0, n)`, 0 < n < 16, in the low lanes of a vector with every other lane zero, read
// without touching a byte outside them: two overlapping 8-byte loads, two 4-byte loads, or the
// first, middle and last byte. Only a run that sits within the first sixteen bytes of its buffer
// comes here (see `stream_parsing_utf8_validate_neon`), so the size-class branches stay cold.
STREAM_PARSING_SIMD_SHIM uint8x16_t
stream_parsing_load_short_u8(const uint8_t *s, ptrdiff_t n) {
  uint64_t low;
  uint64_t high = 0;
  if (n >= 8) {
    uint64_t last;
    __builtin_memcpy(&low, s, 8);
    __builtin_memcpy(&last, s + n - 8, 8);
    // `last` holds s[n-8, n); s[8 + j] is its lane 16 - n + j.
    if (n > 8) high = last >> (8 * (16 - n));
  } else if (n >= 4) {
    uint32_t first4, last4;
    __builtin_memcpy(&first4, s, 4);
    __builtin_memcpy(&last4, s + n - 4, 4);
    // The two words overlap on the lanes both hold, where they hold the same byte.
    low = (uint64_t)first4 | ((uint64_t)last4 << (8 * (n - 4)));
  } else {
    low = (uint64_t)s[0] | ((uint64_t)s[n >> 1] << (8 * (n >> 1))) |
          ((uint64_t)s[n - 1] << (8 * (n - 1)));
  }
  return vreinterpretq_u8_u64(vcombine_u64(vcreate_u64(low), vcreate_u64(high)));
}

// The arm64 validator's whole run loop: 1 when `[from, to)` is well formed UTF-8 in full, 0 when
// not. Nothing before `from` is part of a sequence and no sequence may run past `to`.
//
// Contract on memory: every byte in `[0, to)` of `base` is readable, and nothing past `to` is read.
// Every caller passes the start of the chunk, of the parser's own buffer, or of the one-byte
// `parse(byte:)` scalar as `base`, so this holds at all of them.
//
// No byte goes through memory. The first block's "previous byte" views come from `ext` against
// zero; a run shorter than a block is the sixteen bytes ending at `to` with the lanes before `from`
// cleared; the tail is the sixteen bytes ending at `to` again, overlapping bytes already checked,
// which is harmless because each lane's views are still the bytes truly before it. Measured
// against a 32-byte zero-padded stack scratch, which compiled to `memcpy` calls whose byte stores
// then fed 16-byte reloads, spilled four vector registers around the calls, and armed the stack
// protector.
STREAM_PARSING_SIMD_SHIM int
stream_parsing_utf8_validate_neon(const void *base_pointer, ptrdiff_t from, ptrdiff_t to,
                                  stream_parsing_u8x16 previous_high_table_vector,
                                  stream_parsing_u8x16 previous_low_table_vector,
                                  stream_parsing_u8x16 current_high_table_vector) {
  const uint8_t *p = (const uint8_t *)base_pointer;
  const uint8x16_t ph = (uint8x16_t)previous_high_table_vector;
  const uint8x16_t pl = (uint8x16_t)previous_low_table_vector;
  const uint8x16_t ch = (uint8x16_t)current_high_table_vector;
  ptrdiff_t count = to - from;
  if (count <= 0) return 1;
  // A sequence cut by the end of the run. The block test sees the lead and never the missing
  // continuation, so the last three bytes are checked against what may legally sit there.
  if (p[to - 1] >= 0xC0) return 0;
  if (count >= 2 && p[to - 2] >= 0xE0) return 0;
  if (count >= 3 && p[to - 3] >= 0xF0) return 0;

  uint8x16_t errors;
  if (count < 16) {
    uint8x16_t block;
    if (to >= 16) {
      // The sixteen bytes ending at `to`, the lanes ahead of `from` cleared to read as ASCII.
      const uint8x16_t lane = {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15};
      block = vandq_u8(vld1q_u8(p + to - 16), vcgeq_u8(lane, vdupq_n_u8((uint8_t)(16 - count))));
    } else {
      // Fewer than sixteen bytes exist before `to` at all: assemble the run in the low lanes. The
      // zero lanes after it are ASCII, and the end check above has cleared every lead there.
      block = stream_parsing_load_short_u8(p + from, count);
    }
    errors = stream_parsing_utf8_first_block_errors(block, ph, pl, ch);
  } else {
    const uint8x16_t first = vld1q_u8(p + from);
    errors = stream_parsing_utf8_first_block_errors(first, ph, pl, ch);
    ptrdiff_t i = from + 16;
    // Every block ORs into one accumulator and the run pays one reduction at the end: the
    // validator answers only valid or not. The views are overlapping loads, all at or after `from`.
    for (; i + 16 <= to; i += 16) {
      const uint8_t *q = p + i;
      errors = vorrq_u8(errors, (uint8x16_t)stream_parsing_utf8_block_errors(
                                    (stream_parsing_u8x16)vld1q_u8(q),
                                    (stream_parsing_u8x16)vld1q_u8(q - 1),
                                    (stream_parsing_u8x16)vld1q_u8(q - 2),
                                    (stream_parsing_u8x16)vld1q_u8(q - 3),
                                    previous_high_table_vector, previous_low_table_vector,
                                    current_high_table_vector));
    }
    if (i < to) {
      // The sixteen bytes ending at `to`. Its views are loads too, except where they would reach
      // ahead of `from`: only a 17- or 18-byte run, whose tail starts one or two bytes after
      // `first`, and there they are `first` shifted in from zero.
      const uint8_t *q = p + to - 16;
      uint8x16_t previous2, previous3;
      if (count >= 19) {
        previous2 = vld1q_u8(q - 2);
        previous3 = vld1q_u8(q - 3);
      } else if (count == 18) {
        previous2 = first;
        previous3 = vextq_u8(vdupq_n_u8(0), first, 15);
      } else {
        previous2 = vextq_u8(vdupq_n_u8(0), first, 15);
        previous3 = vextq_u8(vdupq_n_u8(0), first, 14);
      }
      errors = vorrq_u8(errors, (uint8x16_t)stream_parsing_utf8_block_errors(
                                    (stream_parsing_u8x16)vld1q_u8(q),
                                    (stream_parsing_u8x16)vld1q_u8(q - 1),
                                    (stream_parsing_u8x16)previous2,
                                    (stream_parsing_u8x16)previous3,
                                    previous_high_table_vector, previous_low_table_vector,
                                    current_high_table_vector));
    }
  }
  const uint64x2_t words = vreinterpretq_u64_u8(errors);
  return (vgetq_lane_u64(words, 0) | vgetq_lane_u64(words, 1)) == 0;
}

// The arm64 movemask Swift cannot spell: `vshrn_n_u16` takes an immediate, so it does not import
// and no portable SIMD operator lowers to it. Lane n of the input lands in nibble n of the result,
// 0xF where the byte was 0xFF. Measured: one `shrn` + `fmov` answers both "any hit" and "which
// lane" against a `uminv` chain or a `umov` ladder; keep it a leaf returning a scalar, not a struct.
STREAM_PARSING_SIMD_SHIM uint64_t
stream_parsing_movemask_u8(stream_parsing_u8x16 value) {
  return vget_lane_u64(
      vreinterpret_u64_u8(vshrn_n_u16(vreinterpretq_u16_u8((uint8x16_t)value), 4)), 0);
}

// High-bit nibble mask for a 16-byte vector: nibble n is 0xF where byte n >= 0x80, else 0x0.
// Matches `stream_parsing_movemask_u8`'s nibble layout so prefix non-ASCII checks stay in GP
// registers (`highMask & ((mask - 1) & ~mask)`) without a GP -> NEON -> GP round trip or a lane
// index vector.
STREAM_PARSING_SIMD_SHIM uint64_t
stream_parsing_high_movemask_u8(stream_parsing_u8x16 value) {
  uint8x16_t high = vreinterpretq_u8_s8(
      vcltq_s8(vreinterpretq_s8_u8((uint8x16_t)value), vdupq_n_s8(0)));
  return vget_lane_u64(
      vreinterpret_u64_u8(vshrn_n_u16(vreinterpretq_u16_u8(high), 4)), 0);
}

// Whether any byte has its high bit set. This is the NEON equivalent of
// `simd_reduce_max(value) >= 0x80`, exposed here so every arm64 platform gets the same
// two-instruction reduction rather than only Apple platforms where Swift's `simd` module is
// available.
STREAM_PARSING_SIMD_SHIM int
stream_parsing_any_high_u8(stream_parsing_u8x16 value) {
  return vmaxvq_u8((uint8x16_t)value) >= 0x80;
}

// One bit per byte of a 64-byte block, ascending. `vshrn` folds a 16-lane vector to a nibble per
// lane and is the right tool for "which lane"; this is the other question -- four vectors down to
// one word -- and the bit-weight-plus-pairwise-add form is what NEON has for it.
static inline uint64_t stream_parsing_movemask4(
  uint8x16_t m0, uint8x16_t m1, uint8x16_t m2, uint8x16_t m3
) {
  const uint8x16_t bit_mask = {
    0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80,
    0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80
  };
  uint8x16_t sum0 = vpaddq_u8(vandq_u8(m0, bit_mask), vandq_u8(m1, bit_mask));
  uint8x16_t sum1 = vpaddq_u8(vandq_u8(m2, bit_mask), vandq_u8(m3, bit_mask));
  sum0 = vpaddq_u8(sum0, sum1);
  sum0 = vpaddq_u8(sum0, sum0);
  return vgetq_lane_u64(vreinterpretq_u64_u8(sum0), 0);
}

// The same word from a block loaded with `vld4q_u8`, where vector j lane i holds byte 4i + j: three
// shift-right-inserts stack the four vectors' top bits into one lane's high nibble (byte 4i + 3 at
// bit 7 down to 4i at bit 4), a fourth copies that nibble into the low half, and `shrn #4` packs
// lane pairs into bytes -- byte k of the word is bits 8k ... 8k + 7, in order. Five vector
// instructions against `movemask4`'s seven, and only bit 7 of each lane is read, so a class the
// lookup already leaves in bit 7 needs no compare at all. Measured: see the skip classifier.
static inline uint64_t stream_parsing_movemask4_deinterleaved(
  uint8x16_t m0, uint8x16_t m1, uint8x16_t m2, uint8x16_t m3
) {
  uint8x16_t t0 = vsriq_n_u8(m1, m0, 1);
  uint8x16_t t1 = vsriq_n_u8(m3, m2, 1);
  uint8x16_t t2 = vsriq_n_u8(t1, t0, 2);
  uint8x16_t t3 = vsriq_n_u8(t2, t2, 4);
  return vget_lane_u64(vreinterpret_u64_u8(vshrn_n_u16(vreinterpretq_u16_u8(t3), 4)), 0);
}

// Quote parity: bit i becomes the XOR of bits 0...i, which turns a mask of unescaped quotes into
// "is byte i inside a string" -- the opening quote included, the closing one not. One carryless
// multiply by all ones where the target has it, six shift-xors where it does not.
static inline uint64_t stream_parsing_prefix_xor(uint64_t bitmask) {
#if defined(__ARM_FEATURE_AES) || defined(__ARM_FEATURE_CRYPTO)
  return vgetq_lane_u64(
    vreinterpretq_u64_p128(vmull_p64((poly64_t)bitmask, (poly64_t)~0ULL)), 0
  );
#else
  bitmask ^= bitmask << 1;
  bitmask ^= bitmask << 2;
  bitmask ^= bitmask << 4;
  bitmask ^= bitmask << 8;
  bitmask ^= bitmask << 16;
  bitmask ^= bitmask << 32;
  return bitmask;
#endif
}

// MARK: - The skip scanner's block classifier
//
// Measured: composed from Swift's SIMD operators around the movemask shim this comes out half
// scalarised; keep the whole kernel in C, `static inline` so it folds into the Swift caller.

// What `consumeSkipRun` (JSONParserSkip.swift) asks of 64 bytes: the bracket bits outside strings,
// whether the block holds anything the wide path refuses to judge, and the two carries.
STREAM_PARSING_SIMD_SHIM stream_parsing_skip_classes
stream_parsing_classify_skip_block(
  const uint8_t *p, uint64_t in_string_carry, uint64_t ends_odd_carry
) {
  // Deinterleaved: every class here is a function of one byte, so the lanes may hold the block in
  // any order, and `movemask4_deinterleaved` puts the bits back in sequence. The loop that calls
  // this advances by 64 whatever the masks say, so it runs at the kernel's throughput, which is
  // what `ld4` buys; its extra latency (~4 cycles to the first mask) is hidden here.
  // Measured (ns/block, kernel alone): Twitter 8.56 -> 7.61, CITM 8.03 -> 6.75, GSoC 6.73 -> 6.74;
  // typed Twitter +2.2%. The structural classifier below keeps four plain loads: its walk waits
  // on `starts`, and the same change there cost raw Twitter/CITM/GitHub 4.3-4.8%.
  const uint8x16x4_t block = vld4q_u8(p);
  uint8x16_t v0 = block.val[0];
  uint8x16_t v1 = block.val[1];
  uint8x16_t v2 = block.val[2];
  uint8x16_t v3 = block.val[3];

  const uint8x16_t backslash_byte = vdupq_n_u8('\\');
  const uint8x16_t quote_byte = vdupq_n_u8('"');
  uint64_t backslash = stream_parsing_movemask4_deinterleaved(
    vceqq_u8(v0, backslash_byte), vceqq_u8(v1, backslash_byte),
    vceqq_u8(v2, backslash_byte), vceqq_u8(v3, backslash_byte)
  );
  uint64_t quote = stream_parsing_movemask4_deinterleaved(
    vceqq_u8(v0, quote_byte), vceqq_u8(v1, quote_byte),
    vceqq_u8(v2, quote_byte), vceqq_u8(v3, quote_byte)
  );
  quote &= ~stream_parsing_find_escaped(backslash, &ends_odd_carry);

  stream_parsing_skip_classes out;
  out.ends_odd = ends_odd_carry;
  out.non_ascii = vmaxvq_u8(vmaxq_u8(vmaxq_u8(v0, v1), vmaxq_u8(v2, v3))) >= 0x80;

  // A block lying edge to edge inside a string -- most of every block on a payload with long
  // strings -- has no brackets by construction and needs only its two flags, skipping `pmull`
  // and the three table movemasks. Testing `in_string_carry` before `prefix_xor` is equivalent
  // (`prefix_xor(0) == 0`) and takes the branch without waiting on `pmull`.
  if (quote == 0 && in_string_carry == ~(uint64_t)0) {
    out.in_string = ~(uint64_t)0;
    out.brackets = 0;
    out.needs_scalar = vminvq_u8(vminq_u8(vminq_u8(v0, v1), vminq_u8(v2, v3))) < 0x20;
    return out;
  }

  uint64_t in_string = stream_parsing_prefix_xor(quote) ^ in_string_carry;
  out.in_string = (uint64_t)((int64_t)in_string >> 63);

  // A byte is in a class iff (lo_table[b & 0xF] & hi_table[b >> 4]) has the class bit set. Bits
  // 0...6 spell "the scalar switch accepts this byte outside a string", one bit per high nibble
  // row; bit 7 is the bracket class, {B,D} x {5,7} == {'[', ']', '{', '}'} -- a rectangle, the one
  // shape this form carries free. Kinds stay unmasked: the caller reads the bracket byte it hits.
  const uint8x16_t lo_table = {
    0x46, 0x64, 0x66, 0x64, 0x64, 0x6C, 0x64, 0x64,
    0x64, 0x65, 0x65, 0xF2, 0x22, 0xF3, 0x22, 0x20
  };
  const uint8x16_t hi_table = {
    0x01, 0x00, 0x02, 0x04, 0x08, 0x90, 0x20, 0xC0,
    0, 0, 0, 0, 0, 0, 0, 0
  };
  const uint8x16_t low_nibble = vdupq_n_u8(0x0F);
  const uint8x16_t accepted_bits = vdupq_n_u8(0x7F);
  const uint8x16_t space = vdupq_n_u8(0x20);

  uint8x16_t c0 = vandq_u8(
    vqtbl1q_u8(lo_table, vandq_u8(v0, low_nibble)), vqtbl1q_u8(hi_table, vshrq_n_u8(v0, 4))
  );
  uint8x16_t c1 = vandq_u8(
    vqtbl1q_u8(lo_table, vandq_u8(v1, low_nibble)), vqtbl1q_u8(hi_table, vshrq_n_u8(v1, 4))
  );
  uint8x16_t c2 = vandq_u8(
    vqtbl1q_u8(lo_table, vandq_u8(v2, low_nibble)), vqtbl1q_u8(hi_table, vshrq_n_u8(v2, 4))
  );
  uint8x16_t c3 = vandq_u8(
    vqtbl1q_u8(lo_table, vandq_u8(v3, low_nibble)), vqtbl1q_u8(hi_table, vshrq_n_u8(v3, 4))
  );
  uint64_t accepted = stream_parsing_movemask4_deinterleaved(
    vtstq_u8(c0, accepted_bits), vtstq_u8(c1, accepted_bits),
    vtstq_u8(c2, accepted_bits), vtstq_u8(c3, accepted_bits)
  );
  // The bracket class *is* bit 7 of the class byte, the only bit the movemask reads: no test.
  uint64_t brackets = stream_parsing_movemask4_deinterleaved(c0, c1, c2, c3);
  uint64_t control = stream_parsing_movemask4_deinterleaved(
    vcltq_u8(v0, space), vcltq_u8(v1, space), vcltq_u8(v2, space), vcltq_u8(v3, space)
  );

  out.brackets = brackets & ~in_string;
  // Inside a string every control byte is a grammar error; outside one, every byte the switch
  // does not accept is. `in_string` covers the opening quote through the byte before the closing
  // quote, so both quotes land on the side that accepts them.
  out.needs_scalar = ((control & in_string) | (~accepted & ~in_string)) != 0;
  return out;
}

// MARK: - The structural run's block classifier
//
// The same 64 bytes, asked `consumeStructuralBlocks`'s question (JSONParserBlocks.swift): where the
// next token starts, where the string extents are, and whether anything needs the scalar ladder.

// `starts` is one word: `(~in_string & ~ws & ~quote) | (quote & in_string)`. Outside a string every
// non-whitespace non-quote byte is a candidate, token interiors included (the walk clears them as
// its cursor advances). The opening quote is the one byte that is both, so it is added back; the
// closing quote drops out, its extent already consumed by whoever visited the opener.
STREAM_PARSING_SIMD_SHIM stream_parsing_structural_classes
stream_parsing_classify_structural_block(
  const uint8_t *p, uint64_t in_string_carry, uint64_t ends_odd_carry
) {
  // Plain loads and `movemask4`, not the skip classifier's `vld4q_u8` + shift-insert form: that is
  // 14% cheaper per block (9.99 -> 8.57 ns) but ~1.1 ns longer from the load to `starts`, and this
  // walk re-anchors on tokens, so it waits on that latency. Measured: raw Twitter -4.8%, CITM
  // -4.3%, GitHub -4.3% against typed CITM +1.4%, Twitter full +0.9%.
  uint8x16_t v0 = vld1q_u8(p);
  uint8x16_t v1 = vld1q_u8(p + 16);
  uint8x16_t v2 = vld1q_u8(p + 32);
  uint8x16_t v3 = vld1q_u8(p + 48);

  const uint8x16_t backslash_byte = vdupq_n_u8('\\');
  const uint8x16_t quote_byte = vdupq_n_u8('"');
  uint64_t backslash = stream_parsing_movemask4(
    vceqq_u8(v0, backslash_byte), vceqq_u8(v1, backslash_byte),
    vceqq_u8(v2, backslash_byte), vceqq_u8(v3, backslash_byte)
  );
  uint64_t quote = stream_parsing_movemask4(
    vceqq_u8(v0, quote_byte), vceqq_u8(v1, quote_byte),
    vceqq_u8(v2, quote_byte), vceqq_u8(v3, quote_byte)
  );
  quote &= ~stream_parsing_find_escaped(backslash, &ends_odd_carry);

  stream_parsing_structural_classes out;
  out.quote = quote;
  out.backslash = backslash;
  out.ends_odd = ends_odd_carry;
  out.non_ascii = vmaxvq_u8(vmaxq_u8(vmaxq_u8(v0, v1), vmaxq_u8(v2, v3))) >= 0x80;

  // A block lying edge to edge inside a string needs only its flags and carries: by construction it
  // holds no token start. Testing `in_string_carry` before `prefix_xor` folds the whole branch away
  // at compile time for the structural walk, which always passes a zero carry in (previously LLVM
  // could not fold `vmull_p64(0, ~0) == ~0`).
  if (quote == 0 && in_string_carry == ~(uint64_t)0) {
    // Edge to edge inside a string: no byte of it is whitespace outside one, by construction.
    out.in_string = ~(uint64_t)0;
    out.ladder_block = 1;
    out.starts = 0;
    out.scalar_end = 0;
    out.needs_scalar = vminvq_u8(vminq_u8(vminq_u8(v0, v1), vminq_u8(v2, v3))) < 0x20;
    return out;
  }

  uint64_t in_string = stream_parsing_prefix_xor(quote) ^ in_string_carry;
  out.in_string = (uint64_t)((int64_t)in_string >> 63);

  // The same two-table trick the skip classifier documents above, re-encoded: a bit is a rectangle
  // (high nibble rows) x (low nibbles), and eight bits is exactly full, so two are recovered by
  // testing "accepted" as `c != 0` and by sharing one {3,7} x {0..A} rectangle; whitespace gets its
  // own lookup off the low nibble. Measured (twitter ns/block): 9.43 here, 9.87 and 10.53 otherwise.
  const uint8x16_t lo_table = {
    0x12, 0x30, 0x32, 0x30, 0x30, 0x70, 0x30, 0x30,
    0x30, 0x31, 0x39, 0xA2, 0x24, 0xA3, 0x22, 0x20
  };
  const uint8x16_t hi_table = {
    0x01, 0x00, 0x06, 0x18, 0x40, 0x80, 0x20, 0x90,
    0, 0, 0, 0, 0, 0, 0, 0
  };
  // The low nibbles of 09, 0A, 0D and 20 are distinct, so one table indexed by the low nibble
  // holds "the whitespace byte with this low nibble" and one compare against the raw byte answers
  // it. 0xFF is an impossible value in every row but F, which gets 0x00 (no byte 0x?F is zero).
  const uint8x16_t ws_table = {
    0x20, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0x09, 0x0A, 0xFF, 0xFF, 0x0D, 0xFF, 0x00
  };
  const uint8x16_t low_nibble = vdupq_n_u8(0x0F);
  const uint8x16_t space = vdupq_n_u8(0x20);

  uint8x16_t n0 = vandq_u8(v0, low_nibble);
  uint8x16_t n1 = vandq_u8(v1, low_nibble);
  uint8x16_t n2 = vandq_u8(v2, low_nibble);
  uint8x16_t n3 = vandq_u8(v3, low_nibble);
  uint8x16_t c0 = vandq_u8(vqtbl1q_u8(lo_table, n0), vqtbl1q_u8(hi_table, vshrq_n_u8(v0, 4)));
  uint8x16_t c1 = vandq_u8(vqtbl1q_u8(lo_table, n1), vqtbl1q_u8(hi_table, vshrq_n_u8(v1, 4)));
  uint8x16_t c2 = vandq_u8(vqtbl1q_u8(lo_table, n2), vqtbl1q_u8(hi_table, vshrq_n_u8(v2, 4)));
  uint8x16_t c3 = vandq_u8(vqtbl1q_u8(lo_table, n3), vqtbl1q_u8(hi_table, vshrq_n_u8(v3, 4)));

  uint64_t accepted = stream_parsing_movemask4(
    vtstq_u8(c0, c0), vtstq_u8(c1, c1), vtstq_u8(c2, c2), vtstq_u8(c3, c3)
  );
  uint64_t whitespace = stream_parsing_movemask4(
    vceqq_u8(v0, vqtbl1q_u8(ws_table, n0)), vceqq_u8(v1, vqtbl1q_u8(ws_table, n1)),
    vceqq_u8(v2, vqtbl1q_u8(ws_table, n2)), vceqq_u8(v3, vqtbl1q_u8(ws_table, n3))
  );
  uint64_t control = stream_parsing_movemask4(
    vcltq_u8(v0, space), vcltq_u8(v1, space), vcltq_u8(v2, space), vcltq_u8(v3, space)
  );
  // COMMA (0x04) and BRACK (0x80): a test of two class bits the lookups above already produced.
  const uint8x16_t separator_bits = vdupq_n_u8(0x84);
  uint64_t separator = stream_parsing_movemask4(
    vtstq_u8(c0, separator_bits), vtstq_u8(c1, separator_bits),
    vtstq_u8(c2, separator_bits), vtstq_u8(c3, separator_bits)
  );

  // Nothing here for the walk to buy: no string (whose extent it reads off `quote`) and no
  // whitespace *run* outside one (the scan it replaces; a lone separator space the ladder takes in
  // its stride). See the field's comment.
  uint64_t outer_whitespace = whitespace & ~in_string;
  out.ladder_block =
    (outer_whitespace == 0) | ((quote == 0) & ((outer_whitespace & (outer_whitespace << 1)) == 0));
  out.starts = (~(in_string | whitespace | quote)) | (quote & in_string);
  out.scalar_end = whitespace | separator;
  out.needs_scalar = ((control & in_string) | (~accepted & ~in_string)) != 0;
  return out;
}

// MARK: - The base64 decoder's wide tier
//
// `StreamBase64Data`'s on arm64, the twin of `stream_parsing_base64_decode_avx2`: whole groups of
// four characters, sixteen at a time, until fewer than sixteen remain or a block holds a byte outside
// the standard alphabet (`=` included); returns how many it decoded: a multiple of sixteen, or all of
// them when a last, overlapping block covers the remainder.
// `vld4q_u8` splits 64 characters into one vector per position in the group, so packing is two
// shifts and three shift-inserts, and `vst3q_u8` interleaves the 48 bytes back -- exactly 48: unlike
// the AVX2 kernel, nothing is written past the last group.
//
// Not Muła and Lemire's nibble classification, which AVX2.c uses: on Firestorm a two-register `tbl`
// issues as fast as a one-register `tbl` (four a cycle; three- and four-register ones at half and a
// third of that), so the tables are indexed by `text >> 2`, 32 buckets of four bytes covering 0-127.
// Every bucket's alphabet characters share one offset to their sextets (`/` and `+` land in buckets
// of their own), which drops the AVX2 kernel's `/` compare, and one shift indexes both the offset and
// the bucket's mask of which of its four bytes are in the alphabet. A byte >= 128 indexes past both
// tables and reads zero: no offset, no valid bytes. Seven instructions a vector against nine; the
// kernel is bound by SIMD issue, 16.5 against 13.7 GB/s of text on an M1 Pro (PROGRESSION.md,
// "`StreamBase64Data`").

#include <stddef.h>

// Each character's sextet, garbage outside the alphabet, and through `valid` nonzero exactly where
// the character is in the alphabet.
STREAM_PARSING_SIMD_SHIM uint8x16_t
stream_parsing_base64_sextets_neon(uint8x16_t text, uint8x16_t *valid) {
  // Per bucket, sextet minus character as an unsigned byte: `+` 19, `/` 16, digits 4, `A`-`Z` -65,
  // `a`-`z` -71.
  const uint8x16x2_t offsets = {{
    { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 19, 16, 4, 4, 4, 0 },
    { 191, 191, 191, 191, 191, 191, 191, 0, 185, 185, 185, 185, 185, 185, 185, 0 },
  }};
  // Per bucket, bit `text & 3` set for each byte of the alphabet.
  const uint8x16x2_t members = {{
    { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x8, 0x8, 0xF, 0xF, 0x3, 0 },
    { 0xE, 0xF, 0xF, 0xF, 0xF, 0xF, 0x7, 0, 0xE, 0xF, 0xF, 0xF, 0xF, 0xF, 0x7, 0 },
  }};
  const uint8x16_t bits = { 1, 2, 4, 8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
  const uint8x16_t bucket = vshrq_n_u8(text, 2);
  *valid = vandq_u8(vqtbl2q_u8(members, bucket),
                    vqtbl1q_u8(bits, vandq_u8(text, vdupq_n_u8(3))));
  return vaddq_u8(text, vqtbl2q_u8(offsets, bucket));
}

// One block: 64 characters to 48 bytes, or 0, writing nothing, if any character is outside the
// alphabet.
STREAM_PARSING_SIMD_SHIM int
stream_parsing_base64_block_neon(const uint8_t *text_bytes, uint8_t *decoded) {
  const uint8x16x4_t text = vld4q_u8(text_bytes);
  uint8x16_t valid_a, valid_b, valid_c, valid_d;
  const uint8x16_t a = stream_parsing_base64_sextets_neon(text.val[0], &valid_a);
  const uint8x16_t b = stream_parsing_base64_sextets_neon(text.val[1], &valid_b);
  const uint8x16_t c = stream_parsing_base64_sextets_neon(text.val[2], &valid_c);
  const uint8x16_t d = stream_parsing_base64_sextets_neon(text.val[3], &valid_d);
  if (vminvq_u8(vminq_u8(vminq_u8(valid_a, valid_b), vminq_u8(valid_c, valid_d))) == 0) return 0;

  // Every sextet is below 64 here, so a shift-insert needs no masking: `sli` keeps the
  // destination's bits below the shift. 5% over shift-shift-OR.
  uint8x16x3_t bytes;
  bytes.val[0] = vsliq_n_u8(vshrq_n_u8(b, 4), a, 2);
  bytes.val[1] = vsliq_n_u8(vshrq_n_u8(c, 2), b, 4);
  bytes.val[2] = vsliq_n_u8(d, c, 6);
  vst3q_u8(decoded, bytes);
  return 1;
}

STREAM_PARSING_SIMD_SHIM ptrdiff_t
stream_parsing_base64_decode_neon(const void *source, ptrdiff_t groups, void *output) {
  const uint8_t *text_bytes = (const uint8_t *)source;
  uint8_t *decoded = (uint8_t *)output;
  ptrdiff_t group = 0;
  for (; group + 16 <= groups; group += 16) {
    if (!stream_parsing_base64_block_neon(text_bytes + group * 4, decoded + group * 3)) return group;
  }
  // Fewer than sixteen left: one more block ending at the last group, overlapping groups already
  // decoded, which it rewrites with the same bytes.
  if (group < groups && groups >= 16 &&
      stream_parsing_base64_block_neon(text_bytes + (groups - 16) * 4, decoded + (groups - 16) * 3)) {
    return groups;
  }
  return group;
}

// MARK: - The UUID decoder (`StreamUUIDPartial`)
//
// A whole 36-character UUID string, `8-4-4-4-12` hex digits of either case, to its sixteen bytes;
// adapted from swift-uuidv7's `uuidv7_decode`. Three `tbl`s gather each byte's high digit, its low
// digit and the four hyphens; one four-register `tbl` over `c - '0'` both converts and validates
// (`0x10 | value` for a hex digit, 0 for anything else, an index past 63 included); `sli` packs the
// pairs. Reads exactly 36 bytes.
STREAM_PARSING_SIMD_SHIM stream_parsing_uuid_words
stream_parsing_uuid_decode_neon(const void *source) {
  const uint8_t *text = (const uint8_t *)source;
  const uint8x16_t high_positions = {0, 2, 4, 6, 9, 11, 14, 16, 19, 21, 24, 26, 28, 30, 32, 34};
  const uint8x16_t low_positions = {1, 3, 5, 7, 10, 12, 15, 17, 20, 22, 25, 27, 29, 31, 33, 35};
  const uint8x16_t hyphen_positions = {
    8, 13, 18, 23, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF
  };
  // Out-of-range `tbl` lanes read 0, so the twelve unused lanes compare equal to these zeros.
  const uint8x16_t hyphens = {'-', '-', '-', '-', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0};
  const uint8x16x4_t values = {{
    {0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0, 0, 0, 0, 0, 0},
    {0, 0x1A, 0x1B, 0x1C, 0x1D, 0x1E, 0x1F, 0, 0, 0, 0, 0, 0, 0, 0, 0},
    {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0},
    {0, 0x1A, 0x1B, 0x1C, 0x1D, 0x1E, 0x1F, 0, 0, 0, 0, 0, 0, 0, 0, 0}
  }};

  uint32_t tail;
  __builtin_memcpy(&tail, text + 32, 4);
  const uint8x16x3_t characters = {{
    vld1q_u8(text), vld1q_u8(text + 16),
    vreinterpretq_u8_u32(vsetq_lane_u32(tail, vdupq_n_u32(0), 0))
  }};
  const uint8x16x2_t first_32 = {{characters.val[0], characters.val[1]}};
  const uint8x16_t valid = vceqq_u8(vqtbl2q_u8(first_32, hyphen_positions), hyphens);
  const uint8x16_t zero = vdupq_n_u8('0');
  const uint8x16_t high = vqtbl4q_u8(values, vsubq_u8(vqtbl3q_u8(characters, high_positions), zero));
  const uint8x16_t low = vqtbl4q_u8(values, vsubq_u8(vqtbl3q_u8(characters, low_positions), zero));

  // `sli` keeps the low digit's bottom four bits, dropping its 0x10 marker; the high digit's
  // marker shifts out.
  const uint64x2_t words = vreinterpretq_u64_u8(vsliq_n_u8(low, high, 4));
  stream_parsing_uuid_words result;
  result.first = vgetq_lane_u64(words, 0);
  result.second = vgetq_lane_u64(words, 1);
  result.valid = vminvq_u8(vandq_u8(valid, vandq_u8(high, low))) != 0;
  return result;
}

// MARK: - Key hashing (ARM64 hardware CRC32)
//
// `streamHashBytes` on arm64: two independent CRC-32C lanes (`crc32cx`/`crc32cw`/`crc32ch`/`crc32cb`)
// folded into a 64-bit hash with one avalanche multiply. Short keys (<= 8 bytes) take at most two
// loads and two CRC instructions; longer keys process 16 bytes per iteration with an overlapping
// 8-byte tail. Falls back to a two-lane multiply-xor when built for arm64 without CRC32.
#if defined(__ARM_FEATURE_CRC32)
#include <arm_acle.h>
#endif

STREAM_PARSING_SIMD_SHIM uint64_t
stream_parsing_hash_bytes_arm64(const void *base, ptrdiff_t count) {
  const uint8_t *p = (const uint8_t *)base;
#if defined(__ARM_FEATURE_CRC32)
  uint32_t h1 = (uint32_t)count;
  uint32_t h2 = 0x9E3779B9u;
  if (__builtin_expect(count <= 8, 1)) {
    if (count == 8) {
      uint64_t w;
      __builtin_memcpy(&w, p, 8);
      h1 = __crc32cd(h1, w);
      h2 = __crc32cd(h2, (w >> 32) | (w << 32));
    } else if (count >= 4) {
      uint32_t a, b;
      __builtin_memcpy(&a, p, 4);
      __builtin_memcpy(&b, p + count - 4, 4);
      h1 = __crc32cw(h1, a);
      h2 = __crc32cw(h2, b);
    } else if (count >= 2) {
      uint16_t a;
      __builtin_memcpy(&a, p, 2);
      h1 = __crc32ch(h1, a);
      h2 = __crc32cb(h2, p[count - 1]);
    } else if (count == 1) {
      h1 = __crc32cb(h1, p[0]);
      h2 = __crc32cb(h2, p[0]);
    }
  } else {
    ptrdiff_t i = 0;
    for (; i + 16 <= count; i += 16) {
      uint64_t w0, w1;
      __builtin_memcpy(&w0, p + i, 8);
      __builtin_memcpy(&w1, p + i + 8, 8);
      h1 = __crc32cd(h1, w0);
      h2 = __crc32cd(h2, w1);
    }
    if (i < count) {
      if (count - i > 8) {
        uint64_t w0;
        __builtin_memcpy(&w0, p + i, 8);
        h1 = __crc32cd(h1, w0);
      }
      uint64_t w1;
      __builtin_memcpy(&w1, p + count - 8, 8);
      h2 = __crc32cd(h2, w1);
    }
  }
  // CRC-32C already avalanches all 32 bits of both lanes. Mixing `h1 ^ h2` into the low 32 bits
  // ensures every input byte affects the low bucket-index bits while keeping all 64 bits of
  // `(h1, h2)` entropy with no trailing 64-bit multiply.
  return ((uint64_t)h1 << 32) | (uint64_t)(h1 ^ h2);
#else
  const uint64_t prime0 = 0x9E3779B97F4A7C15ULL;
  const uint64_t prime1 = 0xC2B2AE3D27D4EB4FULL;
  uint64_t a = prime0 ^ (uint64_t)count;
  uint64_t b = prime1;
  if (__builtin_expect(count <= 8, 1)) {
    if (count == 8) {
      uint64_t w;
      __builtin_memcpy(&w, p, 8);
      a = (a ^ w) * prime0;
    } else if (count >= 4) {
      uint32_t lo, hi;
      __builtin_memcpy(&lo, p, 4);
      __builtin_memcpy(&hi, p + count - 4, 4);
      a = (a ^ ((uint64_t)lo | ((uint64_t)hi << 32))) * prime0;
    } else if (count >= 2) {
      uint16_t lo;
      __builtin_memcpy(&lo, p, 2);
      a = (a ^ ((uint64_t)lo | ((uint64_t)p[count - 1] << 16))) * prime0;
    } else if (count == 1) {
      a = (a ^ (uint64_t)p[0]) * prime0;
    }
  } else {
    ptrdiff_t i = 0;
    for (; i + 16 <= count; i += 16) {
      uint64_t w0, w1;
      __builtin_memcpy(&w0, p + i, 8);
      __builtin_memcpy(&w1, p + i + 8, 8);
      a = (a ^ w0) * prime0;
      b = (b ^ w1) * prime1;
    }
    if (i < count) {
      if (count - i > 8) {
        uint64_t w0;
        __builtin_memcpy(&w0, p + i, 8);
        a = (a ^ w0) * prime0;
      }
      uint64_t w1;
      __builtin_memcpy(&w1, p + count - 8, 8);
      b = (b ^ w1) * prime1;
    }
  }
  uint64_t hash = a ^ b;
  hash ^= hash >> 33;
  hash *= 0xFF51AFD7ED558CCDULL;
  hash ^= hash >> 29;
  return hash;
#endif
}
#endif

// MARK: - The escaped string tail's block kernel (Unescape.c)
#if (defined(__aarch64__) && defined(__ARM_NEON)) || defined(__x86_64__)

#include <stddef.h>

// Why the kernel returned. `POSITIONAL`: the source or the target ran out of slack, mid-content.
// `STOP`: `source[consumed]` is a quote, a control byte, or the backslash of an escape with a
// diagnostic (an unknown selector, bad hex, a surrogate without its pair). `INVALID`: the block at `source[consumed]` failed the UTF-8 check, which covers
// all 64 of its bytes and so says only that the caller must look for itself. `QUIET`: mid-content
// again, after `STREAM_PARSING_UNESCAPE_QUIET_RUN` blocks without an escape -- text the caller's
// own scan is faster on.
#define STREAM_PARSING_UNESCAPE_POSITIONAL 0u
#define STREAM_PARSING_UNESCAPE_STOP 1u
#define STREAM_PARSING_UNESCAPE_INVALID 2u
#define STREAM_PARSING_UNESCAPE_QUIET 3u

// A block is taken only while this many source bytes are readable and this many target bytes
// writable from the cursors: the block, a surrogate pair begun on its last byte (eleven more),
// and the 64-byte recopy that follows an escape. An escape decoded at position 64, which is how
// an absent one is spelled, reads less: its selector is byte 65 and its recopy starts at byte 66.
#define STREAM_PARSING_UNESCAPE_SOURCE_SLACK 140
#define STREAM_PARSING_UNESCAPE_TARGET_SLACK 140

// The four bytes in front of `source` must be readable too: the UTF-8 check loads them.
#define STREAM_PARSING_UNESCAPE_SOURCE_LEAD 4

// How many blocks are validated from one that holds a non-ASCII byte, itself included.
#define STREAM_PARSING_UNESCAPE_VALIDATION_RUN 16

// How many blocks in a row without an escape end the call.
#define STREAM_PARSING_UNESCAPE_QUIET_RUN 16

// Two words, so the result comes back in registers. Measured on values that end inside their
// first block (`Qwen 3 workspace edit`, 96 of them): returned through a pointer, the caller's
// reload sat behind the kernel's store and its frame grew a stack protector for the
// address-taken local, 3.0% of the typed parse in the caller alone.
typedef struct {
  // Source bytes taken.
  ptrdiff_t consumed;
  // Bytes written, shifted left two, with the reason in the low two bits. The two counts differ
  // by what the escapes decoded removed.
  ptrdiff_t produced_and_reason;
} stream_parsing_unescape_result;

// Copies string content from `source` to `target` in whole 64-byte blocks, decoding escapes
// (`\uXXXX` and surrogate pairs included) and validating UTF-8 (with
// `stream_parsing_utf8_block_errors` and the kernel's own copy of the three tables). Nothing past
// `count` is read and nothing past `room` written; bytes past `produced` in the target are junk.
// Everything up to `consumed` is valid UTF-8 ending on a sequence boundary.
#if defined(__x86_64__)
// The AVX2 kernel, same contract. Precondition: `stream_parsing_has_avx2_block_kernels()`.
stream_parsing_unescape_result stream_parsing_unescape_blocks_avx2(
    const uint8_t *source, ptrdiff_t count, uint8_t *target, ptrdiff_t room);
#else
stream_parsing_unescape_result stream_parsing_unescape_blocks(
    const uint8_t *source, ptrdiff_t count, uint8_t *target, ptrdiff_t room);
#endif

// Byte `nibble` of the kernel's copy of UTF-8 table `table` (0: previous byte's high nibble,
// 1: its low nibble, 2: the current byte's high nibble), for the test that holds it to the
// Swift tables.
uint8_t stream_parsing_unescape_utf8_table(int table, int nibble);

#endif

// MARK: - x86: the AVX2 tier
//
// Defined in AVX2.c, not here: a modular header including `immintrin.h` forces `_Builtin_intrinsics`,
// which some x86-64 SDKs cannot build. `ptrdiff_t` not `long`: `long` is 32 bits on Windows.
#if defined(__x86_64__)

#include <stddef.h>

typedef int8_t stream_parsing_i8x16 __attribute__((ext_vector_type(16)));
typedef uint8_t stream_parsing_u8x16 __attribute__((ext_vector_type(16)));

// Baseline SSE2 movemask (`pmovmskb`): extracts the high bit of each lane into the low 16 bits.
// Avoids Swift lowering `any(mask)` / `all(mask)` to out-of-line `SIMD16<Int8>.min()` / `.max()`
// calls (which spill XMM to the stack on x86-64 because SSE2 has no `pminsb`/`pmaxsb`).
STREAM_PARSING_SIMD_SHIM uint32_t
stream_parsing_movemask_x86(stream_parsing_u8x16 v) {
  return (uint32_t)__builtin_ia32_pmovmskb128((stream_parsing_i8x16)v);
}

// Whether the two kernels below may be called at all. Resolved on first use and cached. Read
// once per process from an out-of-line Swift function, never from an inlined scan loop.
int stream_parsing_has_avx2(void);

// 1 = valid, 0 = invalid. `from`/`to` bound the run; nothing before `from` is part of a sequence
// and no sequence may run past `to`, matching `streamValidateUTF8Scalar`.
// Precondition: `stream_parsing_has_avx2()`.
int stream_parsing_utf8_validate(const void *base, ptrdiff_t from, ptrdiff_t to);

// The escalation tier behind `streamStringRun`: returns the index of the first quote, backslash
// or control byte in `[from, to)`, or `to`, and reports through `out_non_ascii` whether any byte
// before it had its high bit set. Precondition: `stream_parsing_has_avx2()`.
ptrdiff_t stream_parsing_string_run_avx2(const void *base, ptrdiff_t from, ptrdiff_t to,
                                         int *out_non_ascii);

// Whether the two block classifiers below and `stream_parsing_unescape_blocks_avx2` may be called:
// AVX2 plus PCLMULQDQ (the quote parity), BMI1 and BMI2 (the unescape kernel) and POPCNT (no longer
// used by any of them; every AVX2 part has it). A separate question from `stream_parsing_has_avx2`
// so a (hypothetical) AVX2 part without one of them keeps the validator and the string scanner. Resolved on first use and cached with the same probe.
int stream_parsing_has_avx2_block_kernels(void);

// The two 64-byte block classifiers with the NEON kernels' names and signatures, so the Swift walks
// are one source on both architectures. The results are the NEON kernels' but for what the
// structural one declines (`stream_parsing_structural_classes`). Out of line where NEON's are inlined: a
// `target("avx2")` body cannot be inlined into Swift built for baseline x86-64. AVX2.c documents
// the encoding differences. Precondition: `stream_parsing_has_avx2_block_kernels()`.
stream_parsing_skip_classes stream_parsing_classify_skip_block(
    const uint8_t *p, uint64_t in_string_carry, uint64_t ends_odd_carry);
stream_parsing_structural_classes stream_parsing_classify_structural_block(
    const uint8_t *p, uint64_t in_string_carry, uint64_t ends_odd_carry);

// Why `stream_parsing_skip_blocks_avx2` stopped. `HANDOVER`: fewer than 64 bytes are left, or the
// block at `position` holds a byte for the scalar loop. `BRACKET`: the bracket at `position` is the
// skipped container's close, or is in error (past the depth cap, or closing the wrong kind).
// `INVALID`: the bytes from `validate_from` to `position` are not well formed UTF-8.
typedef enum {
  STREAM_PARSING_SKIP_HANDOVER = 0,
  STREAM_PARSING_SKIP_BRACKET = 1,
  STREAM_PARSING_SKIP_INVALID = 2
} stream_parsing_skip_stop;

typedef struct {
  // In: the first byte to read, outside every string. Out: where the loop stopped.
  ptrdiff_t position;
  ptrdiff_t depth;
  uint64_t containers;
  // Out: the start of the bytes not yet checked as UTF-8, which run to `position`, or -1.
  ptrdiff_t validate_from;
  // Out, for `HANDOVER`: the two carries at `position` (`stream_parsing_skip_classes`).
  uint64_t in_string;
  uint64_t ends_odd;
} stream_parsing_skip_state;

// The skip scanner's block loop, whole: 64-byte blocks of `[position, to)` for as long as nothing
// needs the caller. Precondition: `stream_parsing_has_avx2_block_kernels()`.
stream_parsing_skip_stop stream_parsing_skip_blocks_avx2(
    const uint8_t *base, ptrdiff_t to, ptrdiff_t end_depth, stream_parsing_skip_state *state);

// The base64 decoder's wide tier (`StreamBase64Data`): decodes whole groups of four characters from
// `source`, eight at a time, until fewer than eight remain or a block of eight holds a byte outside
// the standard alphabet (`=` included), and returns how many it decoded: a multiple of eight, or all
// of them when a last, overlapping block covers the remainder. The caller decodes the rest. A block
// stores 32 bytes for its 24, so `output` needs room for 8 bytes past the last group's three.
// Precondition: `stream_parsing_has_avx2()`.
ptrdiff_t stream_parsing_base64_decode_avx2(const void *source, ptrdiff_t groups, void *output);

// The UUID decoder's AVX2 twin of `stream_parsing_uuid_decode_neon`: a whole 36-character UUID
// string to its sixteen bytes, reading exactly 36 bytes. Precondition: `stream_parsing_has_avx2()`.
stream_parsing_uuid_words stream_parsing_uuid_decode_avx2(const void *source);

#endif  // __x86_64__

// The Eisel-Lemire power-of-ten table, defined in `Pow10_128.c` and generated -- see the header
// comment there. The array is declared incomplete because Swift imports a sized C array as a
// tuple of that many elements. As with the Double table below, an always-inlined accessor avoids
// a pointer variable's dependent load and lets the caller materialise the array address directly.
extern const uint64_t stream_parsing_pow10_128_storage[];

STREAM_PARSING_SIMD_SHIM const uint64_t *stream_parsing_pow10_128(void) {
  return stream_parsing_pow10_128_storage;
}

// These are part of the generated table's shape, not runtime data. Keeping them as macros lets
// Swift fold both range checks and the index bias instead of loading two exported C globals.
#define STREAM_PARSING_POW10_128_MIN_EXPONENT (-342)
#define STREAM_PARSING_POW10_128_MAX_EXPONENT (308)

// Exact `double` values of 10^q for q in 0 ... 22, generated into `Pow10_Double.c`; in C so it is
// `.rodata` rather than a lazily allocated Swift array global. Reached through an always-inlined
// accessor, not a `const double *const` global, so the address folds into the caller as `adrp`/`add`
// instead of a dependent load. Declared incomplete: Swift imports a sized C array as a tuple.
extern const double stream_parsing_pow10_double_storage[];

STREAM_PARSING_SIMD_SHIM const double *stream_parsing_pow10_double(void) {
  return stream_parsing_pow10_double_storage;
}

#define STREAM_PARSING_POW10_DOUBLE_MIN_EXPONENT (0)
#define STREAM_PARSING_POW10_DOUBLE_MAX_EXPONENT (22)
#define STREAM_PARSING_POW10_DOUBLE_COUNT (23)

// Base64 decoding: four 256-entry tables, one per character position in a group, each mapping a
// byte to its sextet shifted into place, or to 0x01FFFFFF outside the standard alphabet. Generated
// into `Base64.c`, which documents the layout; reached the way the power-of-ten tables are.
extern const uint32_t stream_parsing_base64_decode_storage[];

STREAM_PARSING_SIMD_SHIM const uint32_t *stream_parsing_base64_decode_tables(void) {
  return stream_parsing_base64_decode_storage;
}

// 10^k as an integer for k in 0 ... 16: `streamAccumulateLeadingDigits` scales the magnitude by
// 10^count for the 0...7 numerals it takes from a partial word. A function-local table rather
// than a Swift array, which would be a lazily initialised global.
STREAM_PARSING_SIMD_SHIM uint64_t stream_parsing_pow10_u64(uint32_t k) {
  static const uint64_t table[17] = {
    1ULL, 10ULL, 100ULL, 1000ULL, 10000ULL, 100000ULL, 1000000ULL, 10000000ULL, 100000000ULL,
    1000000000ULL, 10000000000ULL, 100000000000ULL, 1000000000000ULL, 10000000000000ULL,
    100000000000000ULL, 1000000000000000ULL, 10000000000000000ULL
  };
  return table[k];
}


#endif
