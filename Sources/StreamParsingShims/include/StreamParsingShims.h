#ifndef STREAM_PARSING_SHIMS_H
#define STREAM_PARSING_SHIMS_H

#include <stdint.h>

#define STREAM_PARSING_SIMD_SHIM static inline __attribute__((always_inline))

// MARK: - simdjson stage 1's two bit algorithms

// simdjson subtraction mask: bit i marks bytes following an odd-length backslash run.
// Backslash positions are left uncleared; callers mask only disjoint characters.
static inline uint64_t stream_parsing_find_escaped(uint64_t bs_bits, uint64_t *prev_ends_odd) {
  const uint64_t odd_bits = 0xAAAAAAAAAAAAAAAAULL;
  uint64_t prev = *prev_ends_odd;
  uint64_t potential = bs_bits & ~prev;
  uint64_t code = (((potential << 1) | odd_bits) - potential) ^ odd_bits;
  *prev_ends_odd = (code & potential) >> 63;
  return code | prev;
}

// MARK: - The block classifiers' results

typedef struct {
  // `{`, `[`, `}`, `]` outside strings; valid only when `needs_scalar == 0`.
  uint64_t brackets;
  // Carry out: all ones if the block ends inside a string, zero otherwise.
  uint64_t in_string;
  uint64_t ends_odd;
  // Nonzero to re-parse scalar (control in string, or rejected/non-ASCII byte outside).
  uint32_t needs_scalar;
  // Nonzero if any byte >= 0x80; with `needs_scalar == 0`, all lie inside strings.
  uint32_t non_ascii;
} stream_parsing_skip_classes;

typedef struct {
  // Valid only when `needs_scalar == 0`.
  uint64_t starts;
  // Unescaped `"` only; `backslash` includes escaped ones.
  uint64_t quote;
  uint64_t backslash;
  // Number terminators (unmasked by `in_string`); x86-64 also includes `:`, `\f`, 0x1A.
  uint64_t scalar_end;
  uint64_t in_string;
  uint64_t ends_odd;
  // On x86-64, only string control bytes set this; invalid outer bytes stay in `starts`.
  uint32_t needs_scalar;
  uint32_t non_ascii;
  // Nonzero when the scalar ladder beats walking (walking lone spaces cost Mesh 7.0% raw).
  // PROGRESSION.md, "When the walk runs: a signal in the ladder, a verdict per block".
  uint32_t ladder_block;
} stream_parsing_structural_classes;

// Sixteen UUID bytes in string order as two little-endian words (`first` = bytes 0-7).
typedef struct {
  uint64_t first;
  uint64_t second;
  uint32_t valid;
} stream_parsing_uuid_words;

// Swift SIMD cannot express `tbl`; `ext_vector_type(16)` imports as `SIMD16<UInt8>`.
#if defined(__aarch64__) && defined(__ARM_NEON)
#include <arm_neon.h>

typedef uint8_t stream_parsing_u8x16 __attribute__((ext_vector_type(16)));

STREAM_PARSING_SIMD_SHIM stream_parsing_u8x16
stream_parsing_tbl1q_u8(stream_parsing_u8x16 table, stream_parsing_u8x16 indices) {
  return (stream_parsing_u8x16)vqtbl1q_u8((uint8x16_t)table, (uint8x16_t)indices);
}

// Keiser-Lemire UTF-8 block check (nonzero lanes = errors); in C because Swift ran 2.6x slower.
// Callers pass unaligned lookback loads (`ext`-shifted views were 10% slower).
// PROGRESSION.md, "Where the kernel lives, and the two shapes that lost".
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

// Loads `s[0, n)` (0 < n < 16) into low lanes with upper lanes zeroed, without out-of-bounds reads.
STREAM_PARSING_SIMD_SHIM uint8x16_t
stream_parsing_load_short_u8(const uint8_t *s, ptrdiff_t n) {
  uint64_t low;
  uint64_t high = 0;
  if (n >= 8) {
    uint64_t last;
    __builtin_memcpy(&low, s, 8);
    __builtin_memcpy(&last, s + n - 8, 8);
    if (n > 8) high = last >> (8 * (16 - n));
  } else if (n >= 4) {
    uint32_t first4, last4;
    __builtin_memcpy(&first4, s, 4);
    __builtin_memcpy(&last4, s + n - 4, 4);
    low = (uint64_t)first4 | ((uint64_t)last4 << (8 * (n - 4)));
  } else {
    low = (uint64_t)s[0] | ((uint64_t)s[n >> 1] << (8 * (n >> 1))) |
          ((uint64_t)s[n - 1] << (8 * (n - 1)));
  }
  return vreinterpretq_u8_u64(vcombine_u64(vcreate_u64(low), vcreate_u64(high)));
}

// Validates `[from, to)` as complete UTF-8; `[0, to)` must be readable, nothing past `to` is read.
// Kept in registers: a zero-padded stack scratch spilled and armed the stack protector.
// PROGRESSION.md, "Landed: the arm64 UTF-8 validator keeps every byte in registers".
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
  // Reject sequences truncated at `to` (the block check never sees the missing continuation).
  if (p[to - 1] >= 0xC0) return 0;
  if (count >= 2 && p[to - 2] >= 0xE0) return 0;
  if (count >= 3 && p[to - 3] >= 0xF0) return 0;

  uint8x16_t errors;
  if (count < 16) {
    uint8x16_t block;
    if (to >= 16) {
      const uint8x16_t lane = {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15};
      block = vandq_u8(vld1q_u8(p + to - 16), vcgeq_u8(lane, vdupq_n_u8((uint8_t)(16 - count))));
    } else {
      block = stream_parsing_load_short_u8(p + from, count);
    }
    errors = stream_parsing_utf8_first_block_errors(block, ph, pl, ch);
  } else {
    const uint8x16_t first = vld1q_u8(p + from);
    errors = stream_parsing_utf8_first_block_errors(first, ph, pl, ch);
    ptrdiff_t i = from + 16;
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
      // 17-18B runs would look ahead of `from`; shift `first` from zero instead.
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

// Packs lane n into nibble n (`vshrn_n_u16` does not import to Swift); keep scalar return.
// PROGRESSION.md, "Landed: the arm64 movemask, and the lane the mask already held".
STREAM_PARSING_SIMD_SHIM uint64_t
stream_parsing_movemask_u8(stream_parsing_u8x16 value) {
  return vget_lane_u64(
      vreinterpret_u64_u8(vshrn_n_u16(vreinterpretq_u16_u8((uint8x16_t)value), 4)), 0);
}

// High-bit nibble mask matching `stream_parsing_movemask_u8` for GPR prefix checks.
STREAM_PARSING_SIMD_SHIM uint64_t
stream_parsing_high_movemask_u8(stream_parsing_u8x16 value) {
  uint8x16_t high = vreinterpretq_u8_s8(
      vcltq_s8(vreinterpretq_s8_u8((uint8x16_t)value), vdupq_n_s8(0)));
  return vget_lane_u64(
      vreinterpret_u64_u8(vshrn_n_u16(vreinterpretq_u16_u8(high), 4)), 0);
}

// Avoids depending on Apple's `simd` module for a two-instruction arm64 reduction.
STREAM_PARSING_SIMD_SHIM int
stream_parsing_any_high_u8(stream_parsing_u8x16 value) {
  return vmaxvq_u8((uint8x16_t)value) >= 0x80;
}

// 64-byte movemask via pairwise adds of per-lane bit weights.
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

// 64-byte movemask for `vld4q_u8` data; reads only bit 7 of each lane.
static inline uint64_t stream_parsing_movemask4_deinterleaved(
  uint8x16_t m0, uint8x16_t m1, uint8x16_t m2, uint8x16_t m3
) {
  uint8x16_t t0 = vsriq_n_u8(m1, m0, 1);
  uint8x16_t t1 = vsriq_n_u8(m3, m2, 1);
  uint8x16_t t2 = vsriq_n_u8(t1, t0, 2);
  uint8x16_t t3 = vsriq_n_u8(t2, t2, 4);
  return vget_lane_u64(vreinterpret_u64_u8(vshrn_n_u16(vreinterpretq_u16_u8(t3), 4)), 0);
}

// Inclusive prefix XOR (quote parity: opening quote inside, closing quote outside).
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

// In C because Swift SIMD scalarised half of it; `ld4` hides latency at 64B stride (Twitter 8.56 -> 7.61 ns/block).
// PROGRESSION.md, "Landed: the skip classifier's masks from a deinterleaved load".
STREAM_PARSING_SIMD_SHIM stream_parsing_skip_classes
stream_parsing_classify_skip_block(
  const uint8_t *p, uint64_t in_string_carry, uint64_t ends_odd_carry
) {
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

  // All-string fast path: check `in_string_carry` before `prefix_xor` to avoid waiting on `pmull`.
  if (quote == 0 && in_string_carry == ~(uint64_t)0) {
    out.in_string = ~(uint64_t)0;
    out.brackets = 0;
    out.needs_scalar = vminvq_u8(vminq_u8(vminq_u8(v0, v1), vminq_u8(v2, v3))) < 0x20;
    return out;
  }

  uint64_t in_string = stream_parsing_prefix_xor(quote) ^ in_string_carry;
  out.in_string = (uint64_t)((int64_t)in_string >> 63);

  // Nibble-pair lookup: bits 0..6 = outer-accepted bytes, bit 7 = brackets `{}`/`[]`.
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
  uint64_t brackets = stream_parsing_movemask4_deinterleaved(c0, c1, c2, c3);
  uint64_t control = stream_parsing_movemask4_deinterleaved(
    vcltq_u8(v0, space), vcltq_u8(v1, space), vcltq_u8(v2, space), vcltq_u8(v3, space)
  );

  out.brackets = brackets & ~in_string;
  out.needs_scalar = ((control & in_string) | (~accepted & ~in_string)) != 0;
  return out;
}

// MARK: - The structural run's block classifier

// Uses `ld1` + `movemask4`, not `ld4`: lower latency to `starts` (raw Twitter -4.8% with `ld4`).
// PROGRESSION.md, "Rejected: the same load in the structural classifier".
STREAM_PARSING_SIMD_SHIM stream_parsing_structural_classes
stream_parsing_classify_structural_block(
  const uint8_t *p, uint64_t in_string_carry, uint64_t ends_odd_carry
) {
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

  // Checking `in_string_carry` before `prefix_xor` lets LLVM fold this branch away for carry == 0.
  if (quote == 0 && in_string_carry == ~(uint64_t)0) {
    out.in_string = ~(uint64_t)0;
    out.ladder_block = 1;
    out.starts = 0;
    out.scalar_end = 0;
    out.needs_scalar = vminvq_u8(vminq_u8(vminq_u8(v0, v1), vminq_u8(v2, v3))) < 0x20;
    return out;
  }

  uint64_t in_string = stream_parsing_prefix_xor(quote) ^ in_string_carry;
  out.in_string = (uint64_t)((int64_t)in_string >> 63);

  // Two-table byte classifier; `c != 0` = outer-accepted, 0x04 = comma, 0x80 = bracket.
  // PROGRESSION.md, "The structural block classifier's two-table encoding".
  const uint8x16_t lo_table = {
    0x12, 0x30, 0x32, 0x30, 0x30, 0x70, 0x30, 0x30,
    0x30, 0x31, 0x39, 0xA2, 0x24, 0xA3, 0x22, 0x20
  };
  const uint8x16_t hi_table = {
    0x01, 0x00, 0x06, 0x18, 0x40, 0x80, 0x20, 0x90,
    0, 0, 0, 0, 0, 0, 0, 0
  };
  // Low-nibble whitespace lookup; 0xFF never matches rows 0..E, 0x00 never matches row F.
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
  const uint8x16_t separator_bits = vdupq_n_u8(0x84);
  uint64_t separator = stream_parsing_movemask4(
    vtstq_u8(c0, separator_bits), vtstq_u8(c1, separator_bits),
    vtstq_u8(c2, separator_bits), vtstq_u8(c3, separator_bits)
  );

  uint64_t outer_whitespace = whitespace & ~in_string;
  out.ladder_block =
    (outer_whitespace == 0) | ((quote == 0) & ((outer_whitespace & (outer_whitespace << 1)) == 0));
  out.starts = (~(in_string | whitespace | quote)) | (quote & in_string);
  out.scalar_end = whitespace | separator;
  out.needs_scalar = ((control & in_string) | (~accepted & ~in_string)) != 0;
  return out;
}

// MARK: - The base64 decoder's wide tier

// 32-bucket `tbl2` lookup over `text >> 2` (16.5 vs 13.7 GB/s on M1 Pro vs nibble LUTs).
// Decodes whole 4-char groups without writing past the output. PROGRESSION.md, "`StreamBase64Data`".

#include <stddef.h>

STREAM_PARSING_SIMD_SHIM uint8x16_t
stream_parsing_base64_sextets_neon(uint8x16_t text, uint8x16_t *valid) {
  // Per 4-byte bucket: sextet offset (`+` 19, `/` 16, `0-9` 4, `A-Z` -65, `a-z` -71).
  const uint8x16x2_t offsets = {{
    { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 19, 16, 4, 4, 4, 0 },
    { 191, 191, 191, 191, 191, 191, 191, 0, 185, 185, 185, 185, 185, 185, 185, 0 },
  }};
  // Per bucket: bit `text & 3` set for alphabet members.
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

STREAM_PARSING_SIMD_SHIM int
stream_parsing_base64_block_neon(const uint8_t *text_bytes, uint8_t *decoded) {
  const uint8x16x4_t text = vld4q_u8(text_bytes);
  uint8x16_t valid_a, valid_b, valid_c, valid_d;
  const uint8x16_t a = stream_parsing_base64_sextets_neon(text.val[0], &valid_a);
  const uint8x16_t b = stream_parsing_base64_sextets_neon(text.val[1], &valid_b);
  const uint8x16_t c = stream_parsing_base64_sextets_neon(text.val[2], &valid_c);
  const uint8x16_t d = stream_parsing_base64_sextets_neon(text.val[3], &valid_d);
  if (vminvq_u8(vminq_u8(vminq_u8(valid_a, valid_b), vminq_u8(valid_c, valid_d))) == 0) return 0;

  // Sextets < 64, so `sli` packs without masking (5% faster than shift-OR).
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
  if (group < groups && groups >= 16 &&
      stream_parsing_base64_block_neon(text_bytes + (groups - 16) * 4, decoded + (groups - 16) * 3)) {
    return groups;
  }
  return group;
}

// MARK: - The UUID decoder (`StreamUUIDPartial`)

// Adapted from swift-uuidv7; reads 36 bytes. `tbl4` over `c - '0'` yields `0x10 | nibble` or 0.
STREAM_PARSING_SIMD_SHIM stream_parsing_uuid_words
stream_parsing_uuid_decode_neon(const void *source) {
  const uint8_t *text = (const uint8_t *)source;
  const uint8x16_t high_positions = {0, 2, 4, 6, 9, 11, 14, 16, 19, 21, 24, 26, 28, 30, 32, 34};
  const uint8x16_t low_positions = {1, 3, 5, 7, 10, 12, 15, 17, 20, 22, 25, 27, 29, 31, 33, 35};
  const uint8x16_t hyphen_positions = {
    8, 13, 18, 23, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF
  };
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

  // `sli` drops the 0x10 validity markers while packing high and low nibbles.
  const uint64x2_t words = vreinterpretq_u64_u8(vsliq_n_u8(low, high, 4));
  stream_parsing_uuid_words result;
  result.first = vgetq_lane_u64(words, 0);
  result.second = vgetq_lane_u64(words, 1);
  result.valid = vminvq_u8(vandq_u8(valid, vandq_u8(high, low))) != 0;
  return result;
}

// MARK: - Key hashing (ARM64 hardware CRC32)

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
  // Mix `h1 ^ h2` into the low 32 bits so every byte affects the low bucket-index bits.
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

// Return reasons: POSITIONAL = out of slack, STOP = quote/control/diagnostic escape,
// INVALID = failed UTF-8 block check, QUIET = `QUIET_RUN` consecutive escape-free blocks.
#define STREAM_PARSING_UNESCAPE_POSITIONAL 0u
#define STREAM_PARSING_UNESCAPE_STOP 1u
#define STREAM_PARSING_UNESCAPE_INVALID 2u
#define STREAM_PARSING_UNESCAPE_QUIET 3u

// Required readable source and writable target slack (64B block + 11B cross-block surrogate + 64B recopy).
#define STREAM_PARSING_UNESCAPE_SOURCE_SLACK 140
#define STREAM_PARSING_UNESCAPE_TARGET_SLACK 140

// Caller must keep 4 readable bytes ahead of `source` for UTF-8 lookback loads.
#define STREAM_PARSING_UNESCAPE_SOURCE_LEAD 4

#define STREAM_PARSING_UNESCAPE_VALIDATION_RUN 16

#define STREAM_PARSING_UNESCAPE_QUIET_RUN 16

// Returned in registers (returning via out-pointer cost 3.0% from reloads and stack protector).
typedef struct {
  ptrdiff_t consumed;
  // (produced << 2) | reason.
  ptrdiff_t produced_and_reason;
} stream_parsing_unescape_result;

// Unescapes and UTF-8-validates 64-byte blocks; ends on a UTF-8 boundary without exceeding `count`/`room`.
#if defined(__x86_64__)
// Precondition: `stream_parsing_has_avx2_block_kernels()`.
stream_parsing_unescape_result stream_parsing_unescape_blocks_avx2(
    const uint8_t *source, ptrdiff_t count, uint8_t *target, ptrdiff_t room);
#else
stream_parsing_unescape_result stream_parsing_unescape_blocks(
    const uint8_t *source, ptrdiff_t count, uint8_t *target, ptrdiff_t room);
#endif

// Exposes `UTF8.h` tables (0=prev_hi, 1=prev_lo, 2=curr_hi) for test parity checks.
uint8_t stream_parsing_unescape_utf8_table(int table, int nibble);

#endif

// MARK: - x86: the AVX2 tier

// Uses `ptrdiff_t` because `long` is 32 bits on Windows.
#if defined(__x86_64__)

#include <stddef.h>

typedef int8_t stream_parsing_i8x16 __attribute__((ext_vector_type(16)));
typedef uint8_t stream_parsing_u8x16 __attribute__((ext_vector_type(16)));

// SSE2 `pmovmskb`; Swift's `any`/`all` lower to out-of-line min/max calls that spill XMM.
STREAM_PARSING_SIMD_SHIM uint32_t
stream_parsing_movemask_x86(stream_parsing_u8x16 v) {
  return (uint32_t)__builtin_ia32_pmovmskb128((stream_parsing_i8x16)v);
}

// Cached after first probe; read from out-of-line Swift, not inside an inlined scan loop.
int stream_parsing_has_avx2(void);

// Validates `[from, to)` as complete UTF-8 (1 = valid). Precondition: `stream_parsing_has_avx2()`.
int stream_parsing_utf8_validate(const void *base, ptrdiff_t from, ptrdiff_t to);

// First `"`, `\`, or control byte in `[from, to)`, plus high-bit flag. Precondition: `stream_parsing_has_avx2()`.
ptrdiff_t stream_parsing_string_run_avx2(const void *base, ptrdiff_t from, ptrdiff_t to,
                                         int *out_non_ascii);

// AVX2 + PCLMULQDQ + BMI1 + BMI2; cached separately from `has_avx2`. Read once per parser.
int stream_parsing_has_avx2_block_kernels(void);

// Out-of-line AVX2 counterparts of the NEON classifiers. Precondition: `stream_parsing_has_avx2_block_kernels()`.
stream_parsing_skip_classes stream_parsing_classify_skip_block(
    const uint8_t *p, uint64_t in_string_carry, uint64_t ends_odd_carry);
stream_parsing_structural_classes stream_parsing_classify_structural_block(
    const uint8_t *p, uint64_t in_string_carry, uint64_t ends_odd_carry);

typedef struct {
  ptrdiff_t position;
  ptrdiff_t depth;
  uint64_t containers;
  uint64_t in_string;
  uint64_t ends_odd;
} stream_parsing_skip_state;

// Whole 64-byte skip loop with UTF-8 validation. Returns 1 at closing/error bracket, 0 to fall back
// to scalar at `state->position`. Precondition: `stream_parsing_has_avx2_block_kernels()`.
int stream_parsing_skip_blocks_avx2(
    const uint8_t *base, ptrdiff_t to, ptrdiff_t end_depth, stream_parsing_skip_state *state);

// Decodes whole 4-char groups (8 per block); `output` needs 8 bytes of slack past `groups * 3`.
// Precondition: `stream_parsing_has_avx2()`.
ptrdiff_t stream_parsing_base64_decode_avx2(const void *source, ptrdiff_t groups, void *output);

// Reads 36 bytes. Precondition: `stream_parsing_has_avx2()`.
stream_parsing_uuid_words stream_parsing_uuid_decode_avx2(const void *source);

#endif  // __x86_64__

// Incomplete arrays avoid Swift's tuple import; always-inlined accessors fold addresses into callers.
extern const uint64_t stream_parsing_pow10_128_storage[];

STREAM_PARSING_SIMD_SHIM const uint64_t *stream_parsing_pow10_128(void) {
  return stream_parsing_pow10_128_storage;
}

// Macros so Swift folds range checks and bias instead of loading globals.
#define STREAM_PARSING_POW10_128_MIN_EXPONENT (-342)
#define STREAM_PARSING_POW10_128_MAX_EXPONENT (308)

extern const double stream_parsing_pow10_double_storage[];

STREAM_PARSING_SIMD_SHIM const double *stream_parsing_pow10_double(void) {
  return stream_parsing_pow10_double_storage;
}

#define STREAM_PARSING_POW10_DOUBLE_MIN_EXPONENT (0)
#define STREAM_PARSING_POW10_DOUBLE_MAX_EXPONENT (22)
#define STREAM_PARSING_POW10_DOUBLE_COUNT (23)

extern const uint32_t stream_parsing_base64_decode_storage[];

STREAM_PARSING_SIMD_SHIM const uint32_t *stream_parsing_base64_decode_tables(void) {
  return stream_parsing_base64_decode_storage;
}

// Unchecked `k <= 16`; C table avoids a lazily initialized Swift array.
STREAM_PARSING_SIMD_SHIM uint64_t stream_parsing_pow10_u64(uint32_t k) {
  static const uint64_t table[17] = {
    1ULL, 10ULL, 100ULL, 1000ULL, 10000ULL, 100000ULL, 1000000ULL, 10000000ULL, 100000000ULL,
    1000000000ULL, 10000000000ULL, 100000000000ULL, 1000000000000ULL, 10000000000000ULL,
    100000000000000ULL, 1000000000000000ULL, 10000000000000000ULL
  };
  return table[k];
}


#endif
