#include "UTF8.h"

// The escaped string tail's block kernel (`JSONParser.coalescedEscapedBlocks`): string content
// copied to the coalescing buffer 64 bytes at a time, its escapes decoded and its UTF-8 validated.
//
// Nothing here branches on where the escapes are: a mispredicted branch per escape is what bounds
// the per-run loop, and a kernel that branched per block measured no better. Two escapes are
// decoded whether or not the block has two. An absent one is given position 64, where everything it
// writes lands past the output cursor and is overwritten by the next block. PROGRESSION.md,
// "Landed: the escaped string tail, 64 bytes at a time on arm64".
//
// The input cursor does not depend on the data (but for a `\u` across a block's end), so
// consecutive blocks overlap in the pipeline. A backslash that is a block's last byte is carried as
// a bit rather than by moving the next block.
//
// Out of line, unlike the classifiers in the header: it is entered once per run of blocks rather
// than once per token, and one copy serves every sink specialisation.
#if (defined(__aarch64__) && defined(__ARM_NEON)) || defined(__x86_64__)

// `streamSimpleEscapeTable` (StreamScanners.swift) widened to every byte value, zero for everything
// that is not a simple escape (`u` included). `EscapedTailBlockTests` holds it, the hex digits and
// the surrogate rules below to the Swift decoder.
static const uint8_t stream_parsing_simple_escape[256] = {
  ['"'] = '"', ['\\'] = '\\', ['/'] = '/', ['b'] = 0x08,
  ['f'] = 0x0C, ['n'] = 0x0A, ['r'] = 0x0D, ['t'] = 0x09,
};

// A hex digit's value plus one, so that zero says "not a digit".
static const uint8_t stream_parsing_unescape_hex_digit[256] = {
  ['0'] = 1, ['1'] = 2, ['2'] = 3, ['3'] = 4, ['4'] = 5, ['5'] = 6, ['6'] = 7, ['7'] = 8,
  ['8'] = 9, ['9'] = 10,
  ['a'] = 11, ['b'] = 12, ['c'] = 13, ['d'] = 14, ['e'] = 15, ['f'] = 16,
  ['A'] = 11, ['B'] = 12, ['C'] = 13, ['D'] = 14, ['E'] = 15, ['F'] = 16,
};

// A value past 0xFFFF when one of the four is not a digit.
static inline __attribute__((always_inline)) uint32_t
stream_parsing_unescape_hex_quad(const uint8_t *digits) {
  uint32_t a = stream_parsing_unescape_hex_digit[digits[0]];
  uint32_t b = stream_parsing_unescape_hex_digit[digits[1]];
  uint32_t c = stream_parsing_unescape_hex_digit[digits[2]];
  uint32_t d = stream_parsing_unescape_hex_digit[digits[3]];
  if (a == 0 || b == 0 || c == 0 || d == 0) return 0x10000;
  return ((a - 1) << 12) | ((b - 1) << 8) | ((c - 1) << 4) | (d - 1);
}

// The scalar a `\uXXXX` escape at `escape` (block offset `p`, the block's escape starts `starts`)
// spells and, through `taken`, how many source bytes it is: zero for everything the per-escape path
// has a diagnostic for, which is left where it was. The caller keeps twelve bytes readable, and
// five in front of `escape` when `p` is at least six.
//
// A surrogate pair whose halves are both in the block is two six-byte escapes: the high half checks
// the low one and decodes the pair, and the low half (`second`) makes nothing. Every escape before
// it in the block decoded, or the walk would have stopped, so its digits are already checked.
// Taking twelve bytes at every pair, not only at one that crosses the block's end, put the decode
// on the path to the next escape's position and cost the walk 8% on `twitterescaped`.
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
    // `D` then `8` to `B`: the escape six bytes back was a high surrogate.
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
// Four `\uXXXX` escapes in a row, each a three-byte scalar that is not a surrogate, decoded from
// the 24 bytes at `escape` (32 are read) to 12 bytes of UTF-8 in the low lanes of `*utf8`, junk in
// the top four. 0 when the 24 bytes are anything else, and then nothing is concluded.
//
// ASCII-only JSON in a script outside Latin (Python's `json.dumps` default) is runs of exactly
// these, and three-byte scalars alone make the encoding a fixed shuffle: escape i's digits n0..n3
// sit at 6i + 2 .. 6i + 5 and its UTF-8 is
//   0xE0 | n0,   0x80 | n1 << 2 | n2 >> 2,   0x80 | (n2 & 3) << 4 | n3.
// `two` (a constant at each call) asks the same of the first two escapes only: a run's remainder,
// which would otherwise go one escape at a time through the scalar decode.
static inline __attribute__((always_inline)) int
stream_parsing_unescape_four_bmp(const uint8_t *escape, uint8x16_t *utf8, const int two) {
  const uint8x16_t a = vld1q_u8(escape);
  const uint8x16_t b = vld1q_u8(escape + 16);
  // What the 24 bytes must be where they are not digits, and which lanes are digits. The eight
  // lanes of `b` past the 24 bytes are neither, and pass.
  const uint8x16_t expect_a = {'\\', 'u', 0, 0, 0, 0, '\\', 'u', 0, 0, 0, 0, '\\', 'u', 0, 0};
  const uint8x16_t expect_b = {0, 0, '\\', 'u', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0};
  const uint8x16_t digit_a = {0, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0,
                              0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0xFF, 0xFF};
  const uint8x16_t digit_b = {0xFF, 0xFF, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0, 0, 0, 0, 0};
  const uint8x16_t past_b = {0, 0, 0, 0, 0, 0, 0, 0,
                             0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF};
  // OR 0x20 folds `A`-`F` onto `a`-`f`.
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
  // Output byte 3i + r: `x` is n0, n1, n2 for r = 0, 1, 2 and `y` is nothing, n2, n3.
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
  // Three bytes and not a surrogate, on lane 3i where `x` is n0 and the lane after it n1: at
  // least U+0800 (n0 != 0 or n1 >= 8), and not D800-DFFF (n0 == 0xD and n1 >= 8).
  const uint8x16_t n1_high = vcgeq_u8(vextq_u8(x, x, 1), vdupq_n_u8(8));
  const uint8x16_t wide = vorrq_u8(vtstq_u8(x, x), n1_high);
  const uint8x16_t surrogate = vandq_u8(vceqq_u8(x, vdupq_n_u8(0xD)), n1_high);
  const uint8x16_t lead4 = {0xFF, 0, 0, 0xFF, 0, 0, 0xFF, 0, 0, 0xFF, 0, 0, 0, 0, 0, 0};
  const uint8x16_t lead2 = {0xFF, 0, 0, 0xFF, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0};
  const uint8x16_t lead = two ? lead2 : lead4;
  const uint8x16_t range = vornq_u8(vbicq_u8(wide, surrogate), lead);
  if (two) {
    // Only the first 12 bytes of `a` are looked at, and nothing of `b`.
    const uint8x16_t past_a = {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF};
    return vminvq_u8(vandq_u8(vorrq_u8(shape_a, past_a), range)) == 0xFF;
  }
  return vminvq_u8(vandq_u8(vandq_u8(shape_a, shape_b), range)) == 0xFF;
}

#endif

// Whether a `\u` escape's first digit is one a run of three-byte scalars mostly begins with:
// anything but `0` and `d`/`D`. A filter only; the run's own check is the exact one.
static inline __attribute__((always_inline)) int
stream_parsing_unescape_run_lead(uint8_t digit) {
  return digit != '0' && (digit | 0x20) != 'd';
}

#if defined(__aarch64__) && defined(__ARM_NEON)
// Decodes from the escape at `s + q` to `e` for as long as the run holds and starts at or before
// `reach`, then two more escapes if they are there; returns where the run stopped.
//
// Out of line: inlined, LLVM kept its fourteen constants in registers across the block loop, eight
// of them callee-saved and saved on every kernel entry. Hiding them behind an opaque pointer gained
// +6.2% on raw `Twitter escaped` where this form gains +20.8%.
//
// The first test turns away mixed escapes (digits beginning with `0` or `d`: below U+1000, or
// U+D000 up), which would otherwise pay for the shape check at every escape and decode none. It is
// here and not at the call, where its loads cost `LLM message` 3% through a register the block loop
// then spilled. PROGRESSION.md, "Landed: runs of three-byte `\u` escapes decoded four at a time in
// the unescape kernel".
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

// Little-endian in a word, as `JSONParser.utf8Word`.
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
// Sixty-four bytes however many are left in the block: cheaper than a variable-length copy, and
// what the slack the loop bound reserves is for.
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

// 64 for none. `rbit` + `clz` answers 64 for zero by itself.
static inline __attribute__((always_inline)) ptrdiff_t
stream_parsing_unescape_first(uint64_t bits) {
  return bits != 0 ? (ptrdiff_t)__builtin_ctzll(bits) : 64;
}
#endif

// simdjson's newer escape scanner: the backslashes of a block that begin an escape, and through
// `escaped` the bytes that are a selector, a backslash or not. Not `stream_parsing_find_escaped`,
// which marks only the byte after an odd-length run and says nothing of the backslashes inside it.
// `next_is_escaped` carries "the block before ended on an escape's backslash" in and out.
//
// Subtracting the backslashes that may begin an escape from the odd bits (with their successors
// set) carries through each run, leaving a pattern whose XOR with the odd bits marks every second
// position of a run from its own start: the selectors, and one past an odd run's end.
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
    // The last byte taken is a backslash that produced nothing: its escape is the next reader's.
    in -= 1;
  } else if (reason != STREAM_PARSING_UNESCAPE_STOP && previous_high) {
    // The last sequence may continue past here. The bytes of a cut one are given back, so the next
    // reader starts on its lead. Tested on the source, where an escape is ASCII whatever it decodes
    // to.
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
  // `carry`: the block before ended on an escape's backslash, whose selector is this block's first
  // byte. `validating`: how many more blocks are to be validated on the strength of the last one
  // with a non-ASCII byte. `wide`: the block before was validated in full.
  uint64_t carry = 0;
  int previous_high = 0;
  ptrdiff_t validating = 0;
  int wide = 0;
  // Blocks in a row without an escape.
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
    // A quote or a control byte in two operations a vector: flipping bit 1 swaps 0x22 with 0x20
    // and keeps everything below 0x20 below it, so "at most 0x20" afterwards is exactly those.
    uint64_t term = stream_parsing_movemask4(
        vcleq_u8(veorq_u8(v0, flip), space), vcleq_u8(veorq_u8(v1, flip), space),
        vcleq_u8(veorq_u8(v2, flip), space), vcleq_u8(veorq_u8(v3, flip), space));
    // Where the non-ASCII bytes are, a nibble per group of four bytes.
    uint64_t high_groups = vget_lane_u64(vreinterpret_u64_u8(vshrn_n_u16(vreinterpretq_u16_u8(
        vcltzq_s8(vreinterpretq_s8_u8(
            vpmaxq_u8(vpmaxq_u8(v0, v1), vpmaxq_u8(v2, v3))))), 4)), 0);
    int high = high_groups != 0;

    // UTF-8 is checked over the source: an escape is ASCII there, so it ends a sequence.
    //
    // *When.* A non-ASCII block turns validation on for the sixteen blocks from it, ASCII or not.
    // Branching on whether each block needs it goes the data's way in prose with a non-ASCII
    // character every few hundred bytes (`LLM message`).
    //
    // *What.* All four vectors, every block, cost that prose 38% of this kernel. So one is checked,
    // placed a byte ahead of the first non-ASCII group. It reaches the byte after the last
    // non-ASCII one, the lane a cut sequence is reported in, whenever those bytes span at most
    // three groups; a block where they do not pays for all four. A block with none puts the vector
    // on its own first bytes, which checks that the block before did not end mid-sequence.
    //
    // The views are loads at -1/-2/-3 from the vector, so four bytes in front of `src` are the
    // caller's to keep readable.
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
        // A sequence cut by this block's end shows in the next block's first lane, which that
        // block's one vector need not cover: the block after a wide one is checked wide too.
      }
      if (vmaxvq_u8(errors) != 0) {
        // Not necessarily an error in this value (the bytes checked may lie past its closing
        // quote), so the per-run loop takes it from the block's first byte.
        reason = STREAM_PARSING_UNESCAPE_INVALID;
        break;
      }
    }

    uint64_t carry_in = carry;
    uint64_t escaped;
    uint64_t starts = stream_parsing_unescape_starts(bs, &carry, &escaped);
    uint64_t stops = term & ~escaped;

    // The last block's final backslash began a simple escape, whose decoded byte the block store
    // above has just overwritten.
    if (carry_in) d[0] = stream_parsing_simple_escape[s[0]];

    // An absent escape has position 64: its selector read is `s[65]`, and its decoded byte and
    // recopy land at or past `d + 64 - removed`, past everything this block produces.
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
    // `\u`, or a selector with a diagnostic.
    int unhandled = (int)((has0 & (decoded0 == 0)) | (has1 & (decoded1 == 0)));

    // Two tests, not one ORed: the first is known from the masks, the second only after the
    // selector and the table have been loaded, so kept apart the first's mispredictions are found
    // two loads sooner. `advance` is 64 but for a `\u` escape across the block's end.
    ptrdiff_t advance = 64;
    if (__builtin_expect((rest | stops) != 0, 0) || __builtin_expect(unhandled, 0)) {
      // The block again, in order. The stores above are either what this writes too or past where
      // it ends. `\u` is decoded here rather than by the caller: stopping at each cost 17 ns an
      // escape, 3% of raw `GSoC 2018`.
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
        // Marked unlikely for the register allocator: the call clobbers the vector registers the
        // block loop keeps its constants in, and LLVM otherwise saved them on every entry to the
        // walk instead of around the call.
        if (__builtin_expect(s[p + 6] == '\\' && s[p + 18] == '\\', 0)) {
          // Possibly a run of three-byte scalars. It may go past this block, but only as far as its
          // reads and the recopy after it stay inside the source and its writes inside the target.
          // Bounded to the block's own slack, the kernel took 85.2 against 70.2 us on
          // `twitterescaped`.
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
        // A pair's second half makes no bytes.
        ptrdiff_t made;
        uint32_t word = stream_parsing_unescape_utf8(scalar, &made);
        made = second ? 0 : made;
        __builtin_memcpy(e, &word, 4);
        stream_parsing_unescape_recopy(e + made, s + p + taken);
        k += taken - made;
        if (p + taken > 64) {
          // The escape runs past the block (no stop can lie inside one), so the next begins behind
          // it rather than at the next 64.
          advance = p + taken;
          carry = 0;
          break;
        }
      }
      if (stop_at < 64) {
        // `src[consumed]` is the quote, the control byte or the backslash.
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

    // Every block pays for two escapes it may not have, so on text without them the per-run loop's
    // scan is more than twice as fast. After sixteen blocks without one the rest of the run is the
    // loop's, which sends the text back here when the run has ended. Four blocks cost raw `LLM
    // message` 18% against eight, and eight cost 3% at an escape per 256 bytes. PROGRESSION.md,
    // "Landed: long runs without an escape go back to the per-run loop".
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
//
// The block loop above restated for AVX2; the reasons for its rules are given there. `tzcnt`
// answers 64 for an empty mask by itself, which is the absent slot's position.
// `stream_parsing_has_avx2_block_kernels` checks BMI1 and BMI2 as well as AVX2.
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

// `stream_parsing_unescape_four_bmp`, both of its widths at once: how many of the four escapes at
// `escape` were decoded to `utf8` -- all four, the first two when only they are three-byte scalars,
// or none. Reads 28 bytes and writes 14, of which three an escape are good.
STREAM_PARSING_UNESCAPE_AVX2_INLINE int
stream_parsing_unescape_four_bmp_avx2(const uint8_t *escape, uint8_t *utf8) {
  // Two escapes a lane, at the same offsets in both.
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

  // `0x30 + n` and `0x41 + n` / `0x61 + n`: the low nibble, and nine more for a letter.
  const __m256i nibbles = _mm256_add_epi8(
      _mm256_and_si256(text, _mm256_set1_epi8(0x0F)),
      _mm256_andnot_si256(is_decimal, _mm256_set1_epi8(9)));
  // Each escape's four digits to a dword, joined high digit first into its code unit.
  const __m256i digits = _mm256_shuffle_epi8(nibbles, _mm256_setr_epi8(
      2, 3, 4, 5, 8, 9, 10, 11, -1, -1, -1, -1, -1, -1, -1, -1,
      2, 3, 4, 5, 8, 9, 10, 11, -1, -1, -1, -1, -1, -1, -1, -1));
  const __m256i units = _mm256_madd_epi16(
      _mm256_maddubs_epi16(digits, _mm256_set1_epi16(0x0110)), _mm256_set1_epi32(0x00010100));

  // Three bytes and not a surrogate: the top five bits are neither zero nor those of D800-DFFF.
  const __m256i top = _mm256_and_si256(units, _mm256_set1_epi32(0xF800));
  const __m256i outside = _mm256_or_si256(
      _mm256_cmpeq_epi32(top, _mm256_setzero_si256()),
      _mm256_cmpeq_epi32(top, _mm256_set1_epi32(0xD800)));
  const uint32_t bad = (~(uint32_t)_mm256_movemask_epi8(shape) & 0x0FFF0FFFu)
      | ((uint32_t)_mm256_movemask_epi8(outside) & 0x00FF00FFu);
  if ((bad & 0xFFFF) != 0) return 0;

  // 1110xxxx 10xxxxxx 10xxxxxx, little-endian in each dword, then the dwords' three bytes closed up.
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

// `stream_parsing_unescape_bmp_run`: out of line for the reason given there.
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
    // A quote or a control byte: bit 1 flipped, at most 0x20.
    const __m256i f0 = _mm256_xor_si256(v0, flip);
    const __m256i f1 = _mm256_xor_si256(v1, flip);
    uint64_t term = stream_parsing_block_mask(
        _mm256_cmpeq_epi8(_mm256_min_epu8(f0, space), f0),
        _mm256_cmpeq_epi8(_mm256_min_epu8(f1, space), f1));
    int high = _mm256_movemask_epi8(_mm256_or_si256(v0, v1)) != 0;

    // Both registers in full, always: unlike NEON's one vector of four, there is no placement that
    // saves more than half of it.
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
          // See above for the bound.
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
