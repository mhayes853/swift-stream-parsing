import type { WalkthroughTrace } from "../../walkthrough/types";

// The Flow demo's arithmetic: each chunk as a packet of cells, the steps that change the value
// and what they change, how far each run takes the pass, and the line a value travels along to
// its field. Everything is read off the recording.

/** How long a packet takes to come in before it is read, in milliseconds. */
export const ENTER_MS = 460;
/** How long the pass rests between two chunks when it runs by itself. */
export const REST_MS = 620;
/** How long the finished document stays before it clears for the next pass. */
export const FINISHED_MS = 3200;
/** How long it takes to clear. */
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
  /** The bytes of the document it stands for. */
  start: number;
  end: number;
  cut: boolean;
}

/** Each chunk as the cells it is drawn in. A character whose bytes fall in two chunks is in
 *  both, as the bytes each one carries. */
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

/** A member a step changed: what it read before, if anything, and what it reads now. */
export interface Change {
  path: string;
  before?: string;
  after: string;
}

/** A change to the value: the bytes it accounts for and the members it changed. */
export interface Link {
  /** The step after which the value read differently. */
  step: number;
  chunk: number;
  offset: number;
  end: number;
  changes: Change[];
}

/** The steps that are a string's content. The parser hands a chunk's content over in one piece,
 *  so the step that changes the value can be the last of several. */
const CONTENT = new Set(["run", "escape", "held"]);

/**
 * Every step after which the value reads differently from the step before it. A change's bytes
 * are that step's, and where it is string content, those of the content steps straight before
 * it in the same chunk that changed nothing themselves: the bytes the added text was spelled in.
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

/** The last change the value has taken with `arrived` bytes in. */
export function firedLink(all: readonly Link[], arrived: number): Link | null {
  let fired: Link | null = null;
  for (const link of all) {
    if (link.end > arrived) break;
    fired = link;
  }
  return fired;
}

/** The first place the reading stops between two counts: the end of a change passed on the way.
 *  None where no change ends in between. */
export function firstStop(all: readonly Link[], from: number, to: number): number | null {
  return all.find((link) => link.end > from && link.end <= to)?.end ?? null;
}

/** A value's text split where a change began: what it already read, and what the change added. */
export function freshSplit(before: string | undefined, after: string): { held: string; fresh: string } {
  if (before === undefined) return { held: "", fresh: after };
  let same = 0;
  while (same < before.length && same < after.length && before[same] === after[same]) same += 1;
  return { held: after.slice(0, same), fresh: after.slice(same) };
}

/** A member as it is printed, in three parts: what it read before the last change, what that
 *  change added, and a closing quote once a string is whole. `change` is the last change, if it
 *  was to this member. */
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

/** What a byte is part of, for the colour it is read in. */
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

/** The tone of every byte of the document, by the kind of step that consumed it. */
export function tones(trace: WalkthroughTrace): Tone[] {
  const all: Tone[] = new Array(trace.bytes.length).fill("mark");
  for (const step of trace.steps) all.fill(TONES[step.kind] ?? "mark", step.offset, step.offset + step.length);
  return all;
}

/** The chunk a byte arrived in. */
export function chunkOf(trace: WalkthroughTrace, offset: number): number {
  return trace.chunks.find((each) => offset < each.offset + each.length)?.index ?? trace.chunks.length - 1;
}

/** Where the chunk after `bytes` ends, or the end of the document. Part-way through a chunk it
 *  is that chunk's own end. */
export function nextBoundary(trace: WalkthroughTrace, bytes: number): number {
  const chunk = trace.chunks.find((each) => bytes < each.offset + each.length);
  return chunk ? chunk.offset + chunk.length : trace.bytes.length;
}

/** Bytes in, `ms` further into a run up to `target`. */
export function pour(bytes: number, target: number, ms: number, rate: number): number {
  return Math.min(bytes + (rate * Math.max(ms, 0)) / 1000, target);
}

/** The rate for a run from one count to another: reading speed, or faster for a jump over
 *  several chunks, so that it takes no longer than about a second and a half. */
export function pourRate(from: number, to: number): number {
  return Math.max(READ_RATE, (to - from) / 1.5);
}

/** Where each packet is: not sent, coming in or being read, or read. `entering` is the chunk on
 *  its way in before its first byte counts. */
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

/** The line a change travels from the bytes that spelled it to the field it fills: a curve that
 *  leaves and arrives level where the field is beside the stream, and upright where it is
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
