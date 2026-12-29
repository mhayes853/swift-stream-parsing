#include "UTF8.h"

// Branchless 64-byte unescape + UTF-8 kernel: decodes two escapes per block unconditionally
// (absent slots map to offset 64, overwritten next block); out of line to share across sinks.
// PROGRESSION.md, "Landed: the escaped string tail, 64 bytes at a time on arm64".
#if (defined(__aarch64__) && defined(__ARM_NEON)) || defined(__x86_64__)

// Simple escapes only (`u` = 0); `EscapedTailBlockTests` holds this and hex/surrogate rules to Swift.
static const uint8_t stream_parsing_simple_escape[256] = {
  ['"'] = '"', ['\\'] = '\\', ['/'] = '/', ['b'] = 0x08,
  ['f'] = 0x0C, ['n'] = 0x0A, ['r'] = 0x0D, ['t'] = 0x09,
};

// Digit value + 1 (0 = invalid).
static const uint8_t stream_parsing_unescape_hex_digit[256] = {
  ['0'] = 1, ['1'] = 2, ['2'] = 3, ['3'] = 4, ['4'] = 5, ['5'] = 6, ['6'] = 7, ['7'] = 8,
  ['8'] = 9, ['9'] = 10,
  ['a'] = 11, ['b'] = 12, ['c'] = 13, ['d'] = 14, ['e'] = 15, ['f'] = 16,
  ['A'] = 11, ['B'] = 12, ['C'] = 13, ['D'] = 14, ['E'] = 15, ['F'] = 16,
};

// Returns > 0xFFFF on invalid hex.
static inline __attribute__((always_inline)) uint32_t
stream_parsing_unescape_hex_quad(const uint8_t *digits) {
  uint32_t a = stream_parsing_unescape_hex_digit[digits[0]];
  uint32_t b = stream_parsing_unescape_hex_digit[digits[1]];
  uint32_t c = stream_parsing_unescape_hex_digit[digits[2]];
  uint32_t d = stream_parsing_unescape_hex_digit[digits[3]];
  if (a == 0 || b == 0 || c == 0 || d == 0) return 0x10000;
  return ((a - 1) << 12) | ((b - 1) << 8) | ((c - 1) << 4) | (d - 1);
}

// Decodes `\uXXXX` (and cross-block surrogate pairs); `taken = 0` delegates diagnostics to scalar.
// Precondition: 12 readable bytes at `escape`, and 5 ahead when `p >= 6`. In-block pairs take 6+6
// bytes (`second = 1` emits nothing); taking 12 always cost 8% on `twitterescaped`.
static inline __attribute__((always_inline)) uint32_t
stream_parsing_unescape_unicode(const uint8_t *escape, ptrdiff_t p, uint64_t starts,
                                ptrdiff_t *taken, int *second) {
  *taken = 0;
  *second = 0;
  if (escape[1] != 'u') return 0;
  uint32_t unit = stream_parsing_unescape_hex_quad(escape + 2);
  if (unit < 0xD800 || (unit >= 0xE000 && unit <= 0xFFFF)) {
    *taken = 6;
    return unit;
  }
  if (unit >= 0xDC00) {
    // Prior escape at p - 6 was a high surrogate (D8xx..DBxx).
    if (unit <= 0xDFFF && p >= 6 && ((starts >> (p - 6)) & 1) && escape[-5] == 'u'
        && stream_parsing_unescape_hex_digit[escape[-4]] == 0xD + 1
        && (uint32_t)stream_parsing_unescape_hex_digit[escape[-3]] - (0x8 + 1) <= 3) {
      *taken = 6;
      *second = 1;
    }
    return 0;
  }
  if (escape[6] != '\\' || escape[7] != 'u') return 0;
  uint32_t low = stream_parsing_unescape_hex_quad(escape + 8);
  if (low < 0xDC00 || low > 0xDFFF) return 0;
  *taken = p + 6 >= 64 ? 12 : 6;
  return 0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00);
}

#if defined(__aarch64__) && defined(__ARM_NEON)
// Decodes 4 (or 2 when `two != 0`) consecutive non-surrogate 3-byte `\uXXXX` escapes (reads 32B,
// writes 12B UTF-8 into `*utf8` low lanes). Returns 0 on any mismatch without side effects.
static inline __attribute__((always_inline)) int
stream_parsing_unescape_four_bmp(const uint8_t *escape, uint8x16_t *utf8, const int two) {
  const uint8x16_t a = vld1q_u8(escape);
  const uint8x16_t b = vld1q_u8(escape + 16);
  const uint8x16_t expect_a = {'\\', 'u', 0, 0, 0, 0, '\\', 'u', 0, 0, 0, 0, '\\', 'u', 0, 0};
  const uint8x16_t expect_b = {0, 0, '\\', 'u', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0};
  const uint8x16_t digit_a = {0, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0,
                              0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0xFF, 0xFF};
  const uint8x16_t digit_b = {0xFF, 0xFF, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0, 0, 0, 0, 0};
  const uint8x16_t past_b = {0, 0, 0, 0, 0, 0, 0, 0,
                             0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF};
  const uint8x16_t decimal_a = vsubq_u8(a, vdupq_n_u8('0'));
  const uint8x16_t decimal_b = vsubq_u8(b, vdupq_n_u8('0'));
  const uint8x16_t letter_a = vsubq_u8(vorrq_u8(a, vdupq_n_u8(0x20)), vdupq_n_u8('a'));
  const uint8x16_t letter_b = vsubq_u8(vorrq_u8(b, vdupq_n_u8(0x20)), vdupq_n_u8('a'));
  const uint8x16_t is_decimal_a = vcltq_u8(decimal_a, vdupq_n_u8(10));
  const uint8x16_t is_decimal_b = vcltq_u8(decimal_b, vdupq_n_u8(10));
  const uint8x16_t is_digit_a = vorrq_u8(is_decimal_a, vcltq_u8(letter_a, vdupq_n_u8(6)));
  const uint8x16_t is_digit_b = vorrq_u8(is_decimal_b, vcltq_u8(letter_b, vdupq_n_u8(6)));
  const uint8x16_t shape_a = vbslq_u8(digit_a, is_digit_a, vceqq_u8(a, expect_a));
  const uint8x16_t shape_b =
      vorrq_u8(vbslq_u8(digit_b, is_digit_b, vceqq_u8(b, expect_b)), past_b);
  const uint8x16x2_t nibbles = {{
      vbslq_u8(is_decimal_a, decimal_a, vaddq_u8(letter_a, vdupq_n_u8(10))),
      vbslq_u8(is_decimal_b, decimal_b, vaddq_u8(letter_b, vdupq_n_u8(10))),
  }};
  // Output byte 3i + r combines x = (n0, n1, n2) and y = (0, n2, n3) into 3-byte UTF-8.
  const uint8x16_t x_index = {2, 3, 4, 8, 9, 10, 14, 15, 16, 20, 21, 22, 0xFF, 0xFF, 0xFF, 0xFF};
  const uint8x16_t y_index = {0xFF, 4, 5, 0xFF, 10, 11, 0xFF, 16, 17, 0xFF, 22, 23,
                              0xFF, 0xFF, 0xFF, 0xFF};
  const uint8x16_t x = vqtbl2q_u8(nibbles, x_index);
  const uint8x16_t y = vqtbl2q_u8(nibbles, y_index);
  const uint8x16_t x_mask = {0x0F, 0x0F, 0x03, 0x0F, 0x0F, 0x03, 0x0F, 0x0F, 0x03,
                             0x0F, 0x0F, 0x03, 0, 0, 0, 0};
  const int8x16_t x_shift = {0, 2, 4, 0, 2, 4, 0, 2, 4, 0, 2, 4, 0, 0, 0, 0};
  const int8x16_t y_shift = {0, -2, 0, 0, -2, 0, 0, -2, 0, 0, -2, 0, 0, 0, 0, 0};
  const uint8x16_t marks = {0xE0, 0x80, 0x80, 0xE0, 0x80, 0x80, 0xE0, 0x80, 0x80,
                            0xE0, 0x80, 0x80, 0, 0, 0, 0};
  *utf8 = vorrq_u8(vorrq_u8(marks, vshlq_u8(vandq_u8(x, x_mask), x_shift)), vshlq_u8(y, y_shift));
  // Require >= U+0800 (n0 != 0 || n1 >= 8) and non-surrogate (!(n0 == 0xD && n1 >= 8)).
  const uint8x16_t n1_high = vcgeq_u8(vextq_u8(x, x, 1), vdupq_n_u8(8));
  const uint8x16_t wide = vorrq_u8(vtstq_u8(x, x), n1_high);
  const uint8x16_t surrogate = vandq_u8(vceqq_u8(x, vdupq_n_u8(0xD)), n1_high);
  const uint8x16_t lead4 = {0xFF, 0, 0, 0xFF, 0, 0, 0xFF, 0, 0, 0xFF, 0, 0, 0, 0, 0, 0};
  const uint8x16_t lead2 = {0xFF, 0, 0, 0xFF, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0};
  const uint8x16_t lead = two ? lead2 : lead4;
  const uint8x16_t range = vornq_u8(vbicq_u8(wide, surrogate), lead);
  if (two) {
    const uint8x16_t past_a = {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF};
    return vminvq_u8(vandq_u8(vorrq_u8(shape_a, past_a), range)) == 0xFF;
  }
  return vminvq_u8(vandq_u8(vandq_u8(shape_a, shape_b), range)) == 0xFF;
}

#endif

// Fast prefilter for 3-byte BMP runs (rejects leading `0` or `d`/`D`).
static inline __attribute__((always_inline)) int
stream_parsing_unescape_run_lead(uint8_t digit) {
  return digit != '0' && (digit | 0x20) != 'd';
}

#if defined(__aarch64__) && defined(__ARM_NEON)
// Out of line so its 14 vector constants do not spill across the main loop (+20.8% on raw
// `Twitter escaped`); prefilter stays inside to avoid spilling a register in `LLM message` (-3%).
// PROGRESSION.md, "Landed: runs of three-byte `\u` escapes decoded four at a time in the unescape kernel".
static __attribute__((noinline)) ptrdiff_t
stream_parsing_unescape_bmp_run(const uint8_t *s, ptrdiff_t q, uint8_t *e, ptrdiff_t reach) {
  uint8x16_t utf8;
  if (!stream_parsing_unescape_run_lead(s[q + 2]) || !stream_parsing_unescape_run_lead(s[q + 8])) {
    return q;
  }
  while (q <= reach && stream_parsing_unescape_four_bmp(s + q, &utf8, 0)) {
    vst1q_u8(e, utf8);
    e += 12;
    q += 24;
  }
  if (q <= reach && stream_parsing_unescape_four_bmp(s + q, &utf8, 1)) {
    vst1q_u8(e, utf8);
    q += 12;
  }
  return q;
}

#endif

static inline __attribute__((always_inline)) uint32_t
stream_parsing_unescape_utf8(uint32_t scalar, ptrdiff_t *length) {
  if (scalar < 0x80) {
    *length = 1;
    return scalar;
  }
  if (scalar < 0x800) {
    *length = 2;
    return (0xC0 | (scalar >> 6)) | ((0x80 | (scalar & 0x3F)) << 8);
  }
  if (scalar < 0x10000) {
    *length = 3;
    return (0xE0 | (scalar >> 12)) | ((0x80 | ((scalar >> 6) & 0x3F)) << 8)
        | ((0x80 | (scalar & 0x3F)) << 16);
  }
  *length = 4;
  return (0xF0 | (scalar >> 18)) | ((0x80 | ((scalar >> 12) & 0x3F)) << 8)
      | ((0x80 | ((scalar >> 6) & 0x3F)) << 16) | ((0x80 | (scalar & 0x3F)) << 24);
}

#if defined(__aarch64__) && defined(__ARM_NEON)
// Fixed 64-byte recopy (uses the loop's slack to avoid a variable-length copy).
static inline __attribute__((always_inline)) void
stream_parsing_unescape_recopy(uint8_t *target, const uint8_t *source) {
  uint8x16_t r0 = vld1q_u8(source);
  uint8x16_t r1 = vld1q_u8(source + 16);
  uint8x16_t r2 = vld1q_u8(source + 32);
  uint8x16_t r3 = vld1q_u8(source + 48);
  vst1q_u8(target, r0);
  vst1q_u8(target + 16, r1);
  vst1q_u8(target + 32, r2);
  vst1q_u8(target + 48, r3);
}

// Returns 64 when `bits == 0` (lowers to `rbit` + `clz`).
static inline __attribute__((always_inline)) ptrdiff_t
stream_parsing_unescape_first(uint64_t bits) {
  return bits != 0 ? (ptrdiff_t)__builtin_ctzll(bits) : 64;
}
#endif

// simdjson escape scanner: returns escape-starting backslashes, sets `*escaped` to all selector
// positions, and updates `*next_is_escaped` for trailing backslashes.
static inline __attribute__((always_inline)) uint64_t
stream_parsing_unescape_starts(uint64_t backslash, uint64_t *next_is_escaped, uint64_t *escaped) {
  const uint64_t odd_bits = 0xAAAAAAAAAAAAAAAAULL;
  uint64_t potential = backslash & ~*next_is_escaped;
  uint64_t code = (((potential << 1) | odd_bits) - potential) ^ odd_bits;
  *escaped = code ^ (backslash | *next_is_escaped);
  uint64_t starts = code & backslash;
  *next_is_escaped = starts >> 63;
  return starts;
}

uint8_t stream_parsing_unescape_utf8_table(int table, int nibble) {
  return (unsigned)table < 3 ? stream_parsing_utf8_tables[table][nibble & 15] : 0;
}

static inline __attribute__((always_inline)) stream_parsing_unescape_result
stream_parsing_unescape_finish(const uint8_t *src, ptrdiff_t in, ptrdiff_t out, uint64_t carry,
                               int previous_high, uint32_t reason) {
  if (carry) {
    // Trailing backslash belongs to the next reader.
    in -= 1;
  } else if (reason != STREAM_PARSING_UNESCAPE_STOP && previous_high) {
    // Give back any UTF-8 sequence split at `in` (escapes are ASCII in `src`).
    const ptrdiff_t back = stream_parsing_utf8_cut(src + in);
    in -= back;
    out -= back;
  }

  stream_parsing_unescape_result result = { in, (out << 2) | (ptrdiff_t)reason };
  return result;
}

#if defined(__aarch64__) && defined(__ARM_NEON)
__attribute__((noinline, aligned(64)))
stream_parsing_unescape_result stream_parsing_unescape_blocks(
    const uint8_t *src, ptrdiff_t n, uint8_t *dst, ptrdiff_t room) {
  const stream_parsing_u8x16 utf8_previous_high =
      (stream_parsing_u8x16)vld1q_u8(stream_parsing_utf8_tables[0]);
  const stream_parsing_u8x16 utf8_previous_low =
      (stream_parsing_u8x16)vld1q_u8(stream_parsing_utf8_tables[1]);
  const stream_parsing_u8x16 utf8_current_high =
      (stream_parsing_u8x16)vld1q_u8(stream_parsing_utf8_tables[2]);
  const uint8x16_t backslash = vdupq_n_u8('\\');
  const uint8x16_t space = vdupq_n_u8(0x20);
  const uint8x16_t flip = vdupq_n_u8(0x02);
  ptrdiff_t in = 0;
  ptrdiff_t out = 0;
  uint64_t carry = 0;
  int previous_high = 0;
  ptrdiff_t validating = 0;
  int wide = 0;
  ptrdiff_t quiet = 0;
  uint32_t reason = STREAM_PARSING_UNESCAPE_POSITIONAL;

  while (in + STREAM_PARSING_UNESCAPE_SOURCE_SLACK <= n
         && out + STREAM_PARSING_UNESCAPE_TARGET_SLACK <= room) {
    const uint8_t *s = src + in;
    uint8_t *d = dst + out;
    uint8x16_t v0 = vld1q_u8(s);
    uint8x16_t v1 = vld1q_u8(s + 16);
    uint8x16_t v2 = vld1q_u8(s + 32);
    uint8x16_t v3 = vld1q_u8(s + 48);
    vst1q_u8(d, v0);
    vst1q_u8(d + 16, v1);
    vst1q_u8(d + 32, v2);
    vst1q_u8(d + 48, v3);

    uint64_t bs = stream_parsing_movemask4(
        vceqq_u8(v0, backslash), vceqq_u8(v1, backslash),
        vceqq_u8(v2, backslash), vceqq_u8(v3, backslash));
    // Flipping bit 1 maps `"` (0x22) -> 0x20 and keeps controls < 0x20, so `<= 0x20` catches both.
    uint64_t term = stream_parsing_movemask4(
        vcleq_u8(veorq_u8(v0, flip), space), vcleq_u8(veorq_u8(v1, flip), space),
        vcleq_u8(veorq_u8(v2, flip), space), vcleq_u8(veorq_u8(v3, flip), space));
    // Non-ASCII mask, one nibble per 4-byte group.
    uint64_t high_groups = vget_lane_u64(vreinterpret_u64_u8(vshrn_n_u16(vreinterpretq_u16_u8(
        vcltzq_s8(vreinterpretq_s8_u8(
            vpmaxq_u8(vpmaxq_u8(v0, v1), vpmaxq_u8(v2, v3))))), 4)), 0);
    int high = high_groups != 0;

    // Validate 16 blocks after any non-ASCII block. Checking one 16B window at `4*first_group - 1`
    // avoids checking all 4 vectors on sparse UTF-8 (which cost 38% on `LLM message`), falling back
    // to all 4 when non-ASCII spans > 3 groups or follows a wide block. Requires 4B lead before `src`.
    validating = high ? STREAM_PARSING_UNESCAPE_VALIDATION_RUN : validating - 1;
    if (__builtin_expect(validating > 0, 0)) {
      ptrdiff_t first_group = high ? __builtin_ctzll(high_groups) >> 2 : 0;
      ptrdiff_t last_group = high ? (63 - __builtin_clzll(high_groups)) >> 2 : 0;
      const uint8_t *w = s + 4 * first_group - 1;
      uint8x16_t errors = (uint8x16_t)stream_parsing_utf8_block_errors(
          (stream_parsing_u8x16)vld1q_u8(w), (stream_parsing_u8x16)vld1q_u8(w - 1),
          (stream_parsing_u8x16)vld1q_u8(w - 2), (stream_parsing_u8x16)vld1q_u8(w - 3),
          utf8_previous_high, utf8_previous_low, utf8_current_high);
      wide = (last_group - first_group > 2) | wide;
      if (__builtin_expect(wide, 0)) {
        wide = last_group - first_group > 2;
        errors = vorrq_u8(errors, (uint8x16_t)stream_parsing_utf8_block_errors(
            (stream_parsing_u8x16)v0, (stream_parsing_u8x16)vld1q_u8(s - 1),
            (stream_parsing_u8x16)vld1q_u8(s - 2), (stream_parsing_u8x16)vld1q_u8(s - 3),
            utf8_previous_high, utf8_previous_low, utf8_current_high));
        errors = vorrq_u8(errors, (uint8x16_t)stream_parsing_utf8_block_errors(
            (stream_parsing_u8x16)v1, (stream_parsing_u8x16)vld1q_u8(s + 15),
            (stream_parsing_u8x16)vld1q_u8(s + 14), (stream_parsing_u8x16)vld1q_u8(s + 13),
            utf8_previous_high, utf8_previous_low, utf8_current_high));
        errors = vorrq_u8(errors, (uint8x16_t)stream_parsing_utf8_block_errors(
            (stream_parsing_u8x16)v2, (stream_parsing_u8x16)vld1q_u8(s + 31),
            (stream_parsing_u8x16)vld1q_u8(s + 30), (stream_parsing_u8x16)vld1q_u8(s + 29),
            utf8_previous_high, utf8_previous_low, utf8_current_high));
        errors = vorrq_u8(errors, (uint8x16_t)stream_parsing_utf8_block_errors(
            (stream_parsing_u8x16)v3, (stream_parsing_u8x16)vld1q_u8(s + 47),
            (stream_parsing_u8x16)vld1q_u8(s + 46), (stream_parsing_u8x16)vld1q_u8(s + 45),
            utf8_previous_high, utf8_previous_low, utf8_current_high));
      }
      if (vmaxvq_u8(errors) != 0) {
        // Failed bytes may lie past the closing quote; let the per-run loop re-check.
        reason = STREAM_PARSING_UNESCAPE_INVALID;
        break;
      }
    }

    uint64_t carry_in = carry;
    uint64_t escaped;
    uint64_t starts = stream_parsing_unescape_starts(bs, &carry, &escaped);
    uint64_t stops = term & ~escaped;

    // Fix up the carried escape overwritten by the block store.
    if (carry_in) d[0] = stream_parsing_simple_escape[s[0]];

    ptrdiff_t p0 = stream_parsing_unescape_first(starts);
    uint64_t rest = starts & (starts - 1);
    ptrdiff_t p1 = stream_parsing_unescape_first(rest);
    rest &= rest - 1;
    ptrdiff_t has0 = p0 < 64;
    ptrdiff_t has1 = p1 < 64;
    uint8_t decoded0 = stream_parsing_simple_escape[s[p0 + 1]];
    uint8_t decoded1 = stream_parsing_simple_escape[s[p1 + 1]];
    uint8_t *e0 = d + p0;
    uint8_t *e1 = d + p1 - has0;
    e0[0] = decoded0;
    stream_parsing_unescape_recopy(e0 + 1, s + p0 + 2);
    e1[0] = decoded1;
    stream_parsing_unescape_recopy(e1 + 1, s + p1 + 2);
    ptrdiff_t removed = has0 + has1;
    int unhandled = (int)((has0 & (decoded0 == 0)) | (has1 & (decoded1 == 0)));

    // Split conditions so mask-only mispredictions resolve before selector table loads.
    ptrdiff_t advance = 64;
    if (__builtin_expect((rest | stops) != 0, 0) || __builtin_expect(unhandled, 0)) {
      // Replay escapes in order; decoding `\u` inline saves 17 ns/escape (3% of raw `GSoC 2018`).
      ptrdiff_t t = stream_parsing_unescape_first(stops);
      uint64_t pending = t < 64 ? starts & ((1ULL << t) - 1) : starts;
      ptrdiff_t k = 0;
      ptrdiff_t stop_at = t;
      while (pending != 0) {
        ptrdiff_t p = (ptrdiff_t)__builtin_ctzll(pending);
        uint8_t *e = d + p - k;
        uint8_t decoded = stream_parsing_simple_escape[s[p + 1]];
        pending &= pending - 1;
        if (decoded != 0) {
          e[0] = decoded;
          stream_parsing_unescape_recopy(e + 1, s + p + 2);
          k += 1;
          continue;
        }
        // Marked unlikely so LLVM saves loop vector constants around the call, not at entry.
        if (__builtin_expect(s[p + 6] == '\\' && s[p + 18] == '\\', 0)) {
          // Can cross blocks up to remaining slack (capping to one block cost 85.2 vs 70.2 us on `twitterescaped`).
          ptrdiff_t reach = (n - in < room - out ? n - in : room - out) - 88;
          ptrdiff_t q = stream_parsing_unescape_bmp_run(s, p, e, reach);
          if (q != p) {
            e += (q - p) >> 1;
            k += (q - p) >> 1;
            stream_parsing_unescape_recopy(e, s + q);
            pending = q >= 64 ? 0 : pending & (~0ULL << q);
            if (q > 64) {
              advance = q;
              carry = 0;
              break;
            }
            continue;
          }
        }
        ptrdiff_t taken;
        int second;
        uint32_t scalar = stream_parsing_unescape_unicode(s + p, p, starts, &taken, &second);
        if (taken == 0) {
          stop_at = p;
          break;
        }
        ptrdiff_t made;
        uint32_t word = stream_parsing_unescape_utf8(scalar, &made);
        made = second ? 0 : made;
        __builtin_memcpy(e, &word, 4);
        stream_parsing_unescape_recopy(e + made, s + p + taken);
        k += taken - made;
        if (p + taken > 64) {
          advance = p + taken;
          carry = 0;
          break;
        }
      }
      if (stop_at < 64) {
        in += stop_at;
        out += stop_at - k;
        carry = 0;
        reason = STREAM_PARSING_UNESCAPE_STOP;
        break;
      }
      removed = k;
    }

    in += advance;
    out += advance - removed;
    previous_high = high;

    // Hand long escape-free runs back to the faster per-run scanner (4-block threshold cost `LLM message` 18%).
    // PROGRESSION.md, "Landed: long runs without an escape go back to the per-run loop".
    quiet = starts != 0 ? 0 : quiet + 1;
    if (__builtin_expect(quiet >= STREAM_PARSING_UNESCAPE_QUIET_RUN, 0)) {
      reason = STREAM_PARSING_UNESCAPE_QUIET;
      break;
    }
  }

  return stream_parsing_unescape_finish(src, in, out, carry, previous_high, reason);
}
#endif

// MARK: - x86: the same kernel, 32 bytes a register

// AVX2 counterpart of the NEON loop above (`_tzcnt_u64(0) == 64`).
#if defined(__x86_64__)

#define STREAM_PARSING_UNESCAPE_AVX2 __attribute__((target("avx2,bmi,bmi2")))
#define STREAM_PARSING_UNESCAPE_AVX2_INLINE \
  static inline __attribute__((target("avx2,bmi,bmi2"), always_inline))

STREAM_PARSING_UNESCAPE_AVX2_INLINE void
stream_parsing_unescape_recopy_avx2(uint8_t *target, const uint8_t *source) {
  const __m256i low = _mm256_loadu_si256((const __m256i *)source);
  const __m256i high = _mm256_loadu_si256((const __m256i *)(source + 32));
  _mm256_storeu_si256((__m256i *)target, low);
  _mm256_storeu_si256((__m256i *)(target + 32), high);
}

// Decodes 4 or 2 consecutive 3-byte `\uXXXX` escapes (reads 28B, writes 14B); returns 4, 2, or 0.
STREAM_PARSING_UNESCAPE_AVX2_INLINE int
stream_parsing_unescape_four_bmp_avx2(const uint8_t *escape, uint8_t *utf8) {
  const __m256i text = _mm256_inserti128_si256(
      _mm256_castsi128_si256(_mm_loadu_si128((const __m128i *)escape)),
      _mm_loadu_si128((const __m128i *)(escape + 12)), 1);
  const __m256i literals = _mm256_setr_epi8(
      '\\', 'u', 0, 0, 0, 0, '\\', 'u', 0, 0, 0, 0, 0, 0, 0, 0,
      '\\', 'u', 0, 0, 0, 0, '\\', 'u', 0, 0, 0, 0, 0, 0, 0, 0);
  const __m256i digit_lanes = _mm256_setr_epi8(
      0, 0, -1, -1, -1, -1, 0, 0, -1, -1, -1, -1, 0, 0, 0, 0,
      0, 0, -1, -1, -1, -1, 0, 0, -1, -1, -1, -1, 0, 0, 0, 0);
  const __m256i decimal = _mm256_sub_epi8(text, _mm256_set1_epi8('0'));
  const __m256i letter = _mm256_sub_epi8(
      _mm256_or_si256(text, _mm256_set1_epi8(0x20)), _mm256_set1_epi8('a'));
  const __m256i is_decimal =
      _mm256_cmpeq_epi8(_mm256_min_epu8(decimal, _mm256_set1_epi8(9)), decimal);
  const __m256i is_letter =
      _mm256_cmpeq_epi8(_mm256_min_epu8(letter, _mm256_set1_epi8(5)), letter);
  const __m256i shape = _mm256_blendv_epi8(
      _mm256_cmpeq_epi8(text, literals), _mm256_or_si256(is_decimal, is_letter), digit_lanes);

  // ASCII hex to nibble: low nibble + 9 for letters.
  const __m256i nibbles = _mm256_add_epi8(
      _mm256_and_si256(text, _mm256_set1_epi8(0x0F)),
      _mm256_andnot_si256(is_decimal, _mm256_set1_epi8(9)));
  const __m256i digits = _mm256_shuffle_epi8(nibbles, _mm256_setr_epi8(
      2, 3, 4, 5, 8, 9, 10, 11, -1, -1, -1, -1, -1, -1, -1, -1,
      2, 3, 4, 5, 8, 9, 10, 11, -1, -1, -1, -1, -1, -1, -1, -1));
  const __m256i units = _mm256_madd_epi16(
      _mm256_maddubs_epi16(digits, _mm256_set1_epi16(0x0110)), _mm256_set1_epi32(0x00010100));

  // Require >= U+0800 and non-surrogate (top 5 bits neither 0x0000 nor 0xD800).
  const __m256i top = _mm256_and_si256(units, _mm256_set1_epi32(0xF800));
  const __m256i outside = _mm256_or_si256(
      _mm256_cmpeq_epi32(top, _mm256_setzero_si256()),
      _mm256_cmpeq_epi32(top, _mm256_set1_epi32(0xD800)));
  const uint32_t bad = (~(uint32_t)_mm256_movemask_epi8(shape) & 0x0FFF0FFFu)
      | ((uint32_t)_mm256_movemask_epi8(outside) & 0x00FF00FFu);
  if ((bad & 0xFFFF) != 0) return 0;

  const __m256i encoded = _mm256_or_si256(
      _mm256_or_si256(_mm256_srli_epi32(units, 12), _mm256_set1_epi32(0x008080E0)),
      _mm256_or_si256(
          _mm256_and_si256(_mm256_slli_epi32(units, 2), _mm256_set1_epi32(0x3F00)),
          _mm256_and_si256(_mm256_slli_epi32(units, 16), _mm256_set1_epi32(0x3F0000))));
  const __m256i packed = _mm256_shuffle_epi8(encoded, _mm256_setr_epi8(
      0, 1, 2, 4, 5, 6, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
      0, 1, 2, 4, 5, 6, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1));
  _mm_storel_epi64((__m128i *)utf8, _mm256_castsi256_si128(packed));
  _mm_storel_epi64((__m128i *)(utf8 + 6), _mm256_extracti128_si256(packed, 1));
  return bad == 0 ? 4 : 2;
}

STREAM_PARSING_UNESCAPE_AVX2 static __attribute__((noinline)) ptrdiff_t
stream_parsing_unescape_bmp_run_avx2(const uint8_t *s, ptrdiff_t q, uint8_t *e, ptrdiff_t reach) {
  if (!stream_parsing_unescape_run_lead(s[q + 2]) || !stream_parsing_unescape_run_lead(s[q + 8])) {
    return q;
  }
  while (q <= reach) {
    int decoded = stream_parsing_unescape_four_bmp_avx2(s + q, e);
    q += 6 * decoded;
    e += 3 * decoded;
    if (decoded != 4) break;
  }
  return q;
}

STREAM_PARSING_UNESCAPE_AVX2 __attribute__((noinline, aligned(64)))
stream_parsing_unescape_result stream_parsing_unescape_blocks_avx2(
    const uint8_t *src, ptrdiff_t n, uint8_t *dst, ptrdiff_t room) {
  const __m256i ph = STREAM_PARSING_BLOCK_TABLE(stream_parsing_utf8_tables[0]);
  const __m256i pl = STREAM_PARSING_BLOCK_TABLE(stream_parsing_utf8_tables[1]);
  const __m256i ch = STREAM_PARSING_BLOCK_TABLE(stream_parsing_utf8_tables[2]);
  const __m256i backslash = _mm256_set1_epi8('\\');
  const __m256i space = _mm256_set1_epi8(0x20);
  const __m256i flip = _mm256_set1_epi8(0x02);
  ptrdiff_t in = 0;
  ptrdiff_t out = 0;
  uint64_t carry = 0;
  int previous_high = 0;
  ptrdiff_t validating = 0;
  ptrdiff_t quiet = 0;
  uint32_t reason = STREAM_PARSING_UNESCAPE_POSITIONAL;

  while (in + STREAM_PARSING_UNESCAPE_SOURCE_SLACK <= n
         && out + STREAM_PARSING_UNESCAPE_TARGET_SLACK <= room) {
    const uint8_t *s = src + in;
    uint8_t *d = dst + out;
    const __m256i v0 = _mm256_loadu_si256((const __m256i *)s);
    const __m256i v1 = _mm256_loadu_si256((const __m256i *)(s + 32));
    _mm256_storeu_si256((__m256i *)d, v0);
    _mm256_storeu_si256((__m256i *)(d + 32), v1);

    uint64_t bs = stream_parsing_block_mask(
        _mm256_cmpeq_epi8(v0, backslash), _mm256_cmpeq_epi8(v1, backslash));
    const __m256i f0 = _mm256_xor_si256(v0, flip);
    const __m256i f1 = _mm256_xor_si256(v1, flip);
    uint64_t term = stream_parsing_block_mask(
        _mm256_cmpeq_epi8(_mm256_min_epu8(f0, space), f0),
        _mm256_cmpeq_epi8(_mm256_min_epu8(f1, space), f1));
    int high = _mm256_movemask_epi8(_mm256_or_si256(v0, v1)) != 0;

    // Always validate both 32B registers (no single-register shortcut like NEON's 1-of-4).
    validating = high ? STREAM_PARSING_UNESCAPE_VALIDATION_RUN : validating - 1;
    if (__builtin_expect(validating > 0, 0)) {
      const __m256i errors =
          _mm256_or_si256(STREAM_PARSING_UTF8_BLOCK(s), STREAM_PARSING_UTF8_BLOCK(s + 32));
      if (!_mm256_testz_si256(errors, errors)) {
        reason = STREAM_PARSING_UNESCAPE_INVALID;
        break;
      }
    }

    uint64_t carry_in = carry;
    uint64_t escaped;
    uint64_t starts = stream_parsing_unescape_starts(bs, &carry, &escaped);
    uint64_t stops = term & ~escaped;

    if (carry_in) d[0] = stream_parsing_simple_escape[s[0]];

    ptrdiff_t p0 = (ptrdiff_t)_tzcnt_u64(starts);
    uint64_t rest = _blsr_u64(starts);
    ptrdiff_t p1 = (ptrdiff_t)_tzcnt_u64(rest);
    rest = _blsr_u64(rest);
    ptrdiff_t has0 = p0 < 64;
    ptrdiff_t has1 = p1 < 64;
    uint8_t decoded0 = stream_parsing_simple_escape[s[p0 + 1]];
    uint8_t decoded1 = stream_parsing_simple_escape[s[p1 + 1]];
    uint8_t *e0 = d + p0;
    uint8_t *e1 = d + p1 - has0;
    e0[0] = decoded0;
    stream_parsing_unescape_recopy_avx2(e0 + 1, s + p0 + 2);
    e1[0] = decoded1;
    stream_parsing_unescape_recopy_avx2(e1 + 1, s + p1 + 2);
    ptrdiff_t removed = has0 + has1;
    int unhandled = (int)((has0 & (decoded0 == 0)) | (has1 & (decoded1 == 0)));

    ptrdiff_t advance = 64;
    if (__builtin_expect((rest | stops) != 0, 0) || __builtin_expect(unhandled, 0)) {
      ptrdiff_t t = (ptrdiff_t)_tzcnt_u64(stops);
      uint64_t pending = t < 64 ? starts & ((1ULL << t) - 1) : starts;
      ptrdiff_t k = 0;
      ptrdiff_t stop_at = t;
      while (pending != 0) {
        ptrdiff_t p = (ptrdiff_t)_tzcnt_u64(pending);
        uint8_t *e = d + p - k;
        uint8_t decoded = stream_parsing_simple_escape[s[p + 1]];
        pending = _blsr_u64(pending);
        if (decoded != 0) {
          e[0] = decoded;
          stream_parsing_unescape_recopy_avx2(e + 1, s + p + 2);
          k += 1;
          continue;
        }
        if (__builtin_expect(s[p + 6] == '\\' && s[p + 18] == '\\', 0)) {
          ptrdiff_t reach = (n - in < room - out ? n - in : room - out) - 88;
          ptrdiff_t q = stream_parsing_unescape_bmp_run_avx2(s, p, e, reach);
          if (q != p) {
            e += (q - p) >> 1;
            k += (q - p) >> 1;
            stream_parsing_unescape_recopy_avx2(e, s + q);
            pending = q >= 64 ? 0 : pending & (~0ULL << q);
            if (q > 64) {
              advance = q;
              carry = 0;
              break;
            }
            continue;
          }
        }
        ptrdiff_t taken;
        int second;
        uint32_t scalar = stream_parsing_unescape_unicode(s + p, p, starts, &taken, &second);
        if (taken == 0) {
          stop_at = p;
          break;
        }
        ptrdiff_t made;
        uint32_t word = stream_parsing_unescape_utf8(scalar, &made);
        made = second ? 0 : made;
        __builtin_memcpy(e, &word, 4);
        stream_parsing_unescape_recopy_avx2(e + made, s + p + taken);
        k += taken - made;
        if (p + taken > 64) {
          advance = p + taken;
          carry = 0;
          break;
        }
      }
      if (stop_at < 64) {
        in += stop_at;
        out += stop_at - k;
        carry = 0;
        reason = STREAM_PARSING_UNESCAPE_STOP;
        break;
      }
      removed = k;
    }

    in += advance;
    out += advance - removed;
    previous_high = high;

    quiet = starts != 0 ? 0 : quiet + 1;
    if (__builtin_expect(quiet >= STREAM_PARSING_UNESCAPE_QUIET_RUN, 0)) {
      reason = STREAM_PARSING_UNESCAPE_QUIET;
      break;
    }
  }

  return stream_parsing_unescape_finish(src, in, out, carry, previous_high, reason);
}
#endif

#endif
