import type { WalkthroughTrace } from "../../walkthrough/types";

// The punched tape: where each byte sits on it, which holes it punches, and how the tape moves
// when the reader lets go of it. Pure, so the drawing only draws.

export interface TapeLayout {
  /** Width of one byte's column, in pixels. */
  cell: number;
  /** The gap where two chunks are joined. */
  splice: number;
  /** Where each chunk's first column starts. */
  starts: number[];
  width: number;
}

export function tapeLayout(trace: WalkthroughTrace, cell: number, splice: number): TapeLayout {
  const starts: number[] = [];
  let x = 0;
  for (const chunk of trace.chunks) {
    starts.push(x);
    x += chunk.length * cell + splice;
  }
  return { cell, splice, starts, width: x - splice };
}

/** How far along the tape the read head is with `bytes` in. At a chunk's end it rests on the
 *  near side of the splice. */
export function tapeX(trace: WalkthroughTrace, layout: TapeLayout, bytes: number): number {
  const chunk = trace.chunks.find((each) => bytes <= each.offset + each.length) ?? trace.chunks[trace.chunks.length - 1];
  return layout.starts[chunk.index] + (Math.max(bytes, chunk.offset) - chunk.offset) * layout.cell;
}

/** The bytes in with the head `x` along the tape. Over a splice nothing new is under the head,
 *  so the count holds at the chunk's end until the next chunk's first column reaches it. */
export function tapeBytes(trace: WalkthroughTrace, layout: TapeLayout, x: number): number {
  for (const chunk of trace.chunks) {
    const start = layout.starts[chunk.index];
    if (x <= start + chunk.length * layout.cell + (chunk.index === trace.chunks.length - 1 ? 0 : layout.splice)) {
      return chunk.offset + Math.min(Math.max((x - start) / layout.cell, 0), chunk.length);
    }
  }
  return trace.bytes.length;
}

/** The rows of a column, top to bottom: channels 8 to 4, the feed hole, channels 3 to 1. */
export const ROWS = 9;
export const FEED_ROW = 5;

/** The rows a byte punches, the feed hole left out: a hole for every bit that is set. */
export function holes(byte: number): number[] {
  const rows: number[] = [];
  for (let bit = 7; bit >= 0; bit--) {
    if (((byte >> bit) & 1) === 1) rows.push(bit >= 3 ? 7 - bit : 8 - bit);
  }
  return rows;
}

/** What is printed under a column: the character for printable ASCII, otherwise the byte. */
export function printed(byte: number): { text: string; hex: boolean } {
  if (byte > 0x20 && byte < 0x7f) return { text: String.fromCharCode(byte), hex: false };
  return { text: byte.toString(16).toUpperCase().padStart(2, "0"), hex: true };
}

/** The tape coasting after a throw: position and velocity (pixels a second) `ms` later. It
 *  slows by friction and is stopped once it is barely moving. */
export function glide(x: number, velocity: number, ms: number, friction = 3.6): { x: number; velocity: number } {
  const decay = Math.exp((-friction * ms) / 1000);
  const next = velocity * decay;
  return { x: x + (velocity / friction) * (1 - decay), velocity: Math.abs(next) < 12 ? 0 : next };
}

/** The speeds the knob clicks through, in bytes a second. */
export const SPEEDS = [16, 33, 66, 132] as const;

/** Where a drag of `dy` pixels leaves the knob: one detent for every 26 pixels, upward for
 *  faster, held to the ends. */
export function knobAt(from: number, dy: number, detents: number = SPEEDS.length): number {
  return Math.min(Math.max(from + Math.round(-dy / 26), 0), detents - 1);
}

/** How many of the meter's `segments` are lit at `rate` bytes a second. Logarithmic, like a
 *  level meter: each segment is the same ratio above the last, and `full` lights them all. */
export function meterLit(rate: number, segments = 14, full = 1200): number {
  const speed = Math.abs(rate);
  if (speed < 1) return 0;
  return Math.min(segments, Math.max(1, Math.round((Math.log(speed) / Math.log(full)) * segments)));
}

/** The digits of a counter with leading zeros. */
export function digits(value: number, places: number): number[] {
  return [...String(Math.min(Math.max(Math.round(value), 0), 10 ** places - 1)).padStart(places, "0")].map(Number);
}
