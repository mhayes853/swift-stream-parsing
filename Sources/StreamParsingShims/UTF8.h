// Outside `include/` so `immintrin.h` stays out of the modular umbrella header (see AVX2.c).
#ifndef STREAM_PARSING_UTF8_H
#define STREAM_PARSING_UTF8_H

#include "include/StreamParsingShims.h"

#include <stddef.h>

// Mirrored from StreamScanners.swift (checked by `EscapedTailBlockTests`) to avoid out-of-module getter calls.
#define STREAM_UTF8_TOO_SHORT (1 << 0)
#define STREAM_UTF8_TOO_LONG (1 << 1)
#define STREAM_UTF8_OVERLONG_3 (1 << 2)
#define STREAM_UTF8_TOO_LARGE (1 << 3)
#define STREAM_UTF8_SURROGATE (1 << 4)
#define STREAM_UTF8_OVERLONG_2 (1 << 5)
#define STREAM_UTF8_TOO_LARGE_1000 (1 << 6)
#define STREAM_UTF8_OVERLONG_4 (1 << 6)
#define STREAM_UTF8_TWO_CONTINUATIONS (1 << 7)
#define STREAM_UTF8_CARRY \
  (STREAM_UTF8_TOO_SHORT | STREAM_UTF8_TOO_LONG | STREAM_UTF8_TWO_CONTINUATIONS)
#define STREAM_UTF8_HIGH_LOW (STREAM_UTF8_CARRY | STREAM_UTF8_TOO_LARGE | STREAM_UTF8_TOO_LARGE_1000)

// [0] prev high nibble, [1] prev low nibble, [2] current high nibble.
static const uint8_t stream_parsing_utf8_tables[3][16] = {
  {
    STREAM_UTF8_TOO_LONG, STREAM_UTF8_TOO_LONG, STREAM_UTF8_TOO_LONG, STREAM_UTF8_TOO_LONG,
    STREAM_UTF8_TOO_LONG, STREAM_UTF8_TOO_LONG, STREAM_UTF8_TOO_LONG, STREAM_UTF8_TOO_LONG,
    STREAM_UTF8_TWO_CONTINUATIONS, STREAM_UTF8_TWO_CONTINUATIONS,
    STREAM_UTF8_TWO_CONTINUATIONS, STREAM_UTF8_TWO_CONTINUATIONS,
    STREAM_UTF8_TOO_SHORT | STREAM_UTF8_OVERLONG_2,
    STREAM_UTF8_TOO_SHORT,
    STREAM_UTF8_TOO_SHORT | STREAM_UTF8_OVERLONG_3 | STREAM_UTF8_SURROGATE,
    STREAM_UTF8_TOO_SHORT | STREAM_UTF8_TOO_LARGE | STREAM_UTF8_TOO_LARGE_1000
      | STREAM_UTF8_OVERLONG_4,
  },
  {
    STREAM_UTF8_CARRY | STREAM_UTF8_OVERLONG_3 | STREAM_UTF8_OVERLONG_2 | STREAM_UTF8_OVERLONG_4,
    STREAM_UTF8_CARRY | STREAM_UTF8_OVERLONG_2,
    STREAM_UTF8_CARRY,
    STREAM_UTF8_CARRY,
    STREAM_UTF8_CARRY | STREAM_UTF8_TOO_LARGE,
    STREAM_UTF8_HIGH_LOW, STREAM_UTF8_HIGH_LOW, STREAM_UTF8_HIGH_LOW, STREAM_UTF8_HIGH_LOW,
    STREAM_UTF8_HIGH_LOW, STREAM_UTF8_HIGH_LOW, STREAM_UTF8_HIGH_LOW, STREAM_UTF8_HIGH_LOW,
    STREAM_UTF8_HIGH_LOW | STREAM_UTF8_SURROGATE,
    STREAM_UTF8_HIGH_LOW, STREAM_UTF8_HIGH_LOW,
  },
  {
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
    STREAM_UTF8_TOO_SHORT, STREAM_UTF8_TOO_SHORT, STREAM_UTF8_TOO_SHORT, STREAM_UTF8_TOO_SHORT,
  },
};

// Length (0..3) of an incomplete UTF-8 sequence ending at `end`; reads 3 bytes before `end`.
static inline __attribute__((always_inline)) ptrdiff_t
stream_parsing_utf8_cut(const uint8_t *end) {
  if (end[-1] >= 0xC0) return 1;
  if (end[-2] >= 0xE0) return 2;
  if (end[-3] >= 0xF0) return 3;
  return 0;
}

#if defined(__x86_64__)

#include <immintrin.h>

// Callers must be `target("avx2")`; inlining into baseline x86-64 triggers an LLVM fatal error.
#define STREAM_PARSING_AVX2_INLINE static inline __attribute__((target("avx2"), always_inline))

// Broadcasts a 16B `.rodata` table instead of materializing a 32B literal.
#define STREAM_PARSING_BLOCK_TABLE(table) \
  _mm256_broadcastsi128_si256(_mm_loadu_si128((const __m128i *)(table)))

STREAM_PARSING_AVX2_INLINE uint64_t
stream_parsing_block_mask(__m256i low, __m256i high) {
  return (uint64_t)(uint32_t)_mm256_movemask_epi8(low)
      | ((uint64_t)(uint32_t)_mm256_movemask_epi8(high) << 32);
}

// Keiser-Lemire UTF-8 block check; nonzero lanes are errors.
STREAM_PARSING_AVX2_INLINE __m256i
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

// Unaligned lookback loads use load ports instead of competing on the shuffle port. Expects `ph`, `pl`, `ch`.
#define STREAM_PARSING_UTF8_BLOCK(q)                                         \
  stream_parsing_utf8_errors(_mm256_loadu_si256((const __m256i *)(q)),       \
                             _mm256_loadu_si256((const __m256i *)((q) - 1)), \
                             _mm256_loadu_si256((const __m256i *)((q) - 2)), \
                             _mm256_loadu_si256((const __m256i *)((q) - 3)), ph, pl, ch)

#endif  // __x86_64__

#endif
