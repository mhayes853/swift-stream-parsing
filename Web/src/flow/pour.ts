import type { WalkthroughTrace } from "../walkthrough/types";

// Everything here is read off the recording.

export const ENTER_MS = 460;
export const REST_MS = 620;
export const FINISHED_MS = 3200;
export const CLEAR_MS = 420;
/** How fast a packet is read, in bytes a second: slow enough to follow. */
export const READ_RATE = 46;
/** How long the reading stops where the value changes, while the change travels to its field. */
export const HOLD_MS = 440;

/** One character of the document and the bytes that encode it. */
export interface Slot {
  char: string;
  start: number;
  end: number;
}

const encoder = new TextEncoder();
const hex = (byte: number) => byte.toString(16).toUpperCase().padStart(2, "0");

export function slots(trace: WalkthroughTrace): Slot[] {
  let offset = 0;
  return [...trace.document].map((char) => {
    const start = offset;
    offset += encoder.encode(char).length;
    return { char, start, end: offset };
  });
}

/** A piece of a packet: a character, or the bytes of one the chunk cut, as hex. */
export interface Cell {
  text: string;
  start: number;
  end: number;
  cut: boolean;
}

/** A character whose bytes fall in two chunks is in both, as the bytes each one carries. */
export function packets(trace: WalkthroughTrace): Cell[][] {
  const places = slots(trace);
  return trace.chunks.map((chunk) => {
    const close = chunk.offset + chunk.length;
    return places
      .filter((slot) => slot.start < close && slot.end > chunk.offset)
      .map((slot) => {
        const start = Math.max(slot.start, chunk.offset);
        const end = Math.min(slot.end, close);
        const cut = start > slot.start || end < slot.end;
        return { text: cut ? trace.bytes.slice(start, end).map(hex).join(" ") : slot.char, start, end, cut };
      });
  });
}

export interface Change {
  path: string;
  before?: string;
  after: string;
}

/** A change to the value: the bytes it accounts for and the members it changed. */
export interface Link {
  step: number;
  chunk: number;
  offset: number;
  end: number;
  changes: Change[];
}

/** The parser hands a chunk's content over in one piece, so the step that changes the value can
 *  be the last of several. */
const CONTENT = new Set(["run", "escape", "held"]);

/**
 * A change's bytes are its step's and, where it is string content, those of the content steps
 * straight before it in the same chunk that changed nothing themselves: the bytes the added text
 * was spelled in.
 */
export function links(trace: WalkthroughTrace): Link[] {
  const found: Link[] = [];
  let before = new Map<string, string>();
  // Where the run of unchanged content steps leading up to this one began.
  let pending: number | null = null;
  for (const step of trace.steps) {
    const now = new Map(step.value.flatMap((member) => (member.text === undefined ? [] : [[member.path, member.text] as const])));
    const changes: Change[] = [];
    for (const [path, after] of now) if (after !== undefined && before.get(path) !== after) changes.push({ path, before: before.get(path), after });
    const content = CONTENT.has(step.kind);
    if (changes.length > 0 && step.length > 0) {
      found.push({ step: step.index, chunk: step.chunk, offset: content && pending !== null ? pending : step.offset, end: step.offset + step.length, changes });
      pending = null;
    } else if (content && step.length > 0) {
      pending ??= step.offset;
    } else {
      pending = null;
    }
    before = now;
  }
  return found;
}

export function firedLink(all: readonly Link[], arrived: number): Link | null {
  let fired: Link | null = null;
  for (const link of all) {
    if (link.end > arrived) break;
    fired = link;
  }
  return fired;
}

export function firstStop(all: readonly Link[], from: number, to: number): number | null {
  return all.find((link) => link.end > from && link.end <= to)?.end ?? null;
}

export function freshSplit(before: string | undefined, after: string): { held: string; fresh: string } {
  if (before === undefined) return { held: "", fresh: after };
  let same = 0;
  while (same < before.length && same < after.length && before[same] === after[same]) same += 1;
  return { held: after.slice(0, same), fresh: after.slice(same) };
}

/** `change` is the last change to the value, if it was to this member. */
export function valueParts(
  row: { kind: string; text?: string; streaming: boolean },
  change?: Change
): { held: string; fresh: string; tail: string } | null {
  if (row.text === undefined) return null;
  const string = row.kind === "StreamString";
  const quote = string ? '"' : "";
  const tail = string && !row.streaming ? '"' : "";
  if (!change || change.after !== row.text) return { held: quote + row.text, fresh: "", tail };
  const { held, fresh } = freshSplit(change.before, change.after);
  // A string's opening quote arrives with its first change.
  return change.before === undefined ? { held: "", fresh: quote + fresh, tail } : { held: quote + held, fresh, tail };
}

export type Tone = "key" | "str" | "num" | "lit" | "skip" | "mark";

const TONES: Record<string, Tone> = {
  key: "key",
  string: "str",
  stringOpen: "str",
  run: "str",
  escape: "str",
  held: "str",
  stringClose: "str",
  number: "num",
  literal: "lit",
  skip: "skip"
};

export function tones(trace: WalkthroughTrace): Tone[] {
  const all: Tone[] = new Array(trace.bytes.length).fill("mark");
  for (const step of trace.steps) all.fill(TONES[step.kind] ?? "mark", step.offset, step.offset + step.length);
  return all;
}

export function chunkOf(trace: WalkthroughTrace, offset: number): number {
  return trace.chunks.find((each) => offset < each.offset + each.length)?.index ?? trace.chunks.length - 1;
}

export function nextBoundary(trace: WalkthroughTrace, bytes: number): number {
  const chunk = trace.chunks.find((each) => bytes < each.offset + each.length);
  return chunk ? chunk.offset + chunk.length : trace.bytes.length;
}

export function pour(bytes: number, target: number, ms: number, rate: number): number {
  return Math.min(bytes + (rate * Math.max(ms, 0)) / 1000, target);
}

/** Reading speed, or faster for a jump over several chunks, so that it takes no longer than
 *  about a second and a half. */
export function pourRate(from: number, to: number): number {
  return Math.max(READ_RATE, (to - from) / 1.5);
}

/** `entering` is the chunk on its way in, before its first byte counts. */
export type PacketState = "await" | "now" | "in";

export function packetState(trace: WalkthroughTrace, index: number, arrived: number, entering: number | null): PacketState {
  const { offset, length } = trace.chunks[index];
  if (arrived >= offset + length) return "in";
  return index === entering || arrived > offset ? "now" : "await";
}

export interface Point {
  x: number;
  y: number;
}

/** Leaves and arrives level where the field is beside the stream, and upright where it is
 *  `below`. */
export function beamPath(from: Point, to: Point, below = false): string {
  const dx = to.x - from.x;
  const dy = to.y - from.y;
  const a = below ? { x: from.x, y: from.y + dy * 0.5 } : { x: from.x + dx * 0.5, y: from.y };
  const b = below ? { x: to.x, y: to.y - dy * 0.5 } : { x: to.x - dx * 0.5, y: to.y };
  const n = (value: number) => value.toFixed(1);
  return `M${n(from.x)} ${n(from.y)}C${n(a.x)} ${n(a.y)} ${n(b.x)} ${n(b.y)} ${n(to.x)} ${n(to.y)}`;
}

/** One connection for each field a chunk updated, even when the sink wrote it several times. */
export function connections(all: readonly Link[], through: Link | null) {
  const edges = new Map<string, { chunk: number; path: string }>();
  if (through) {
    for (const link of all) {
      for (const { path } of link.changes) {
        edges.set(`${link.chunk}:${path}`, { chunk: link.chunk, path });
      }
      if (link === through) break;
    }
  }
  return [...edges.values()];
}
