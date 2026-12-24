import type { WalkthroughTrace } from "../../walkthrough/types";

// The Flow demo's arithmetic: the document as a slot for every character, which slots are full,
// and how far one press takes the pass. Everything is read off the recording's bytes and chunks.

/** How long a byte is in the air between being sent and landing in the document. The value
 *  counts it when it lands. */
export const FLIGHT_MS = 760;
/** How the pass runs by itself. */
export const FLOW_PACE = { rate: 62, pauseMs: 900 };
/** How fast a chunk the reader sent runs in, in bytes a second. */
export const POUR_RATE = 84;

/** One character of the document and the bytes that encode it. */
export interface Slot {
  char: string;
  start: number;
  end: number;
  /** The chunk its last byte comes in. */
  chunk: number;
  /** A chunk starts at this character, or inside it. */
  opens: boolean;
}

const encoder = new TextEncoder();

export function slots(trace: WalkthroughTrace): Slot[] {
  let offset = 0;
  return [...trace.document].map((char) => {
    const start = offset;
    offset += encoder.encode(char).length;
    const chunk = chunkOf(trace, offset - 1);
    return { char, start, end: offset, chunk, opens: chunk > 0 && start <= trace.chunks[chunk].offset };
  });
}

/** The chunk a byte arrived in. */
export function chunkOf(trace: WalkthroughTrace, offset: number): number {
  return trace.chunks.find((each) => offset < each.offset + each.length)?.index ?? trace.chunks.length - 1;
}

/** Nothing of it yet; some of its bytes and not the rest; all of them on their way; in. */
export type SlotState = "await" | "cut" | "fly" | "in";

export function slotState(slot: Slot, sent: number, landed: number): SlotState {
  if (slot.end <= landed) return "in";
  if (slot.end <= sent) return "fly";
  return slot.start < landed ? "cut" : "await";
}

/** The bytes a cut character has so far, as hex. */
export function cutBytes(trace: WalkthroughTrace, slot: Slot, landed: number): string[] {
  return trace.bytes.slice(slot.start, Math.min(landed, slot.end)).map((byte) => byte.toString(16).toUpperCase().padStart(2, "0"));
}

/** Where the chunk after `bytes` ends, or the end of the document. Part-way through a chunk it
 *  is that chunk's own end. */
export function nextBoundary(trace: WalkthroughTrace, bytes: number): number {
  const chunk = trace.chunks.find((each) => bytes < each.offset + each.length);
  return chunk ? chunk.offset + chunk.length : trace.bytes.length;
}

/** Bytes in, `ms` further into a run up to `target`. A long run goes faster, so that jumping
 *  over several chunks takes no longer than about a second. */
export function pour(bytes: number, target: number, ms: number, rate: number): number {
  return Math.min(bytes + (rate * Math.max(ms, 0)) / 1000, target);
}

export function pourRate(from: number, to: number): number {
  return Math.max(POUR_RATE, (to - from) / 0.9);
}

/** How many bytes had been sent at a time. */
export interface Sent {
  time: number;
  bytes: number;
}

/** What has landed by `now`: what had been sent a flight ago. */
export function landedBy(log: readonly Sent[], now: number, flight = FLIGHT_MS): number {
  let landed = 0;
  for (const { time, bytes } of log) {
    if (time > now - flight) break;
    landed = bytes;
  }
  return landed;
}

/** The log without what can no longer change an answer: all but the last entry already landed. */
export function trimLog(log: readonly Sent[], now: number, flight = FLIGHT_MS): Sent[] {
  let keep = 0;
  while (keep + 1 < log.length && log[keep + 1].time <= now - flight) keep += 1;
  return log.slice(keep);
}

/** Where a character comes from, relative to its slot: upstream, which is to the left, above or
 *  below by turns, and turned. The same for a given place every time. */
export function launch(index: number): { dx: number; dy: number; turn: number } {
  const roll = (n: number) => {
    const value = Math.sin(index * 91.7 + n * 47.3) * 9631.17;
    return value - Math.floor(value);
  };
  const side = index % 2 === 0 ? 1 : -1;
  return { dx: -(170 + roll(1) * 330), dy: side * (24 + roll(2) * 120), turn: side * (30 + roll(3) * 150) };
}

/** How full a chunk is, 0 to 1. */
export function chunkFill(trace: WalkthroughTrace, index: number, landed: number): number {
  const { offset, length } = trace.chunks[index];
  return Math.min(Math.max((landed - offset) / length, 0), 1);
}
