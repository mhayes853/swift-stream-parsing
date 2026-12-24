import type { Step, ValueMember, WalkthroughTrace } from "../walkthrough/types";

// The hero's demo: the recording fed to the page a byte at a time, by itself or by the reader.
// How many bytes are in is the only state. Everything drawn is read off the recording at that
// count: the chunk it falls in, the value the parser held, the step the count stops inside.

export interface DemoFrame {
  /** Bytes of the document that are in. */
  arrived: number;
  /** The chunk the last of them belongs to. */
  chunk: number;
  /** Stopped where a chunk ends, or before the first byte: nothing is mid-flight. */
  waiting: boolean;
  /** Every chunk has arrived. */
  done: boolean;
}

/** What is on screen once `arrived` bytes are in. A fraction of a byte is not a byte. */
export function frameAt(trace: WalkthroughTrace, arrived: number): DemoFrame {
  const total = trace.bytes.length;
  const count = Math.min(Math.max(Math.floor(arrived), 0), total);
  const chunk = trace.chunks.find((each) => count <= each.offset + each.length) ?? trace.chunks[trace.chunks.length - 1];
  const done = count === total;
  return { arrived: count, chunk: chunk.index, waiting: !done && (count === 0 || count === chunk.offset + chunk.length), done };
}

/** The last frame, for when nothing is allowed to move. */
export function demoEnd(trace: WalkthroughTrace): DemoFrame {
  return frameAt(trace, trace.bytes.length);
}

/** Where a pass is: bytes in, as a fraction so a drawing can move smoothly between two, and the
 *  time left to wait at the chunk boundary it is stopped on. */
export interface Transport {
  bytes: number;
  wait: number;
}

/** How a pass runs by itself: bytes a second, and the wait where one chunk ends and the next
 *  has not arrived. */
export interface Pace {
  rate: number;
  pauseMs: number;
}

export const DEMO_PACE: Pace = { rate: 66, pauseMs: 620 };

export const START: Transport = { bytes: 0, wait: 0 };

/** The pass `ms` later. It stops at the end of each chunk for `pauseMs`, and at the end of the
 *  document for good. */
export function advance(trace: WalkthroughTrace, from: Transport, ms: number, pace: Pace): Transport {
  const total = trace.bytes.length;
  let { bytes, wait } = from;
  let left = Math.max(ms, 0);
  while (left > 0 && bytes < total) {
    if (wait > 0) {
      const spent = Math.min(wait, left);
      wait -= spent;
      left -= spent;
      continue;
    }
    const chunk = trace.chunks.find((each) => bytes < each.offset + each.length)!;
    const boundary = chunk.offset + chunk.length;
    const reach = bytes + (pace.rate * left) / 1000;
    if (reach < boundary) return { bytes: reach, wait: 0 };
    left -= ((boundary - bytes) / pace.rate) * 1000;
    bytes = boundary;
    wait = boundary < total ? pace.pauseMs : 0;
  }
  return { bytes: Math.min(bytes, total), wait: bytes >= total ? 0 : wait };
}

/** How long one pass takes by itself: every byte, and the waits between chunks. */
export function demoDuration(trace: WalkthroughTrace, pace: Pace = DEMO_PACE): number {
  return (trace.bytes.length / pace.rate) * 1000 + (trace.chunks.length - 1) * pace.pauseMs;
}

/** The value the recording holds once `arrived` bytes have been consumed: that of the last step
 *  lying wholly inside them. */
export function demoValue(trace: WalkthroughTrace, arrived: number): ValueMember[] {
  let value = trace.steps[0].value;
  for (const step of trace.steps) {
    if (step.offset + step.length > arrived) break;
    // `finish()` consumes nothing and sits at the end; it only counts once everything is in.
    if (step.kind === "finish" && arrived < trace.bytes.length) break;
    value = step.value;
  }
  return value;
}

/** The step the recording was part-way through with `arrived` bytes in: the one whose bytes the
 *  count cuts. None where the count falls between two steps. */
export function demoInside(trace: WalkthroughTrace, arrived: number): Step | null {
  return trace.steps.find((step) => step.length > 0 && step.offset < arrived && arrived < step.offset + step.length) ?? null;
}

/** The document split at a byte count, on a character boundary: what has arrived and what has
 *  not. A character the count cuts through is not shown until all of it is in. */
export function splitDocument(trace: WalkthroughTrace, arrived: number): { seen: string; unseen: string } {
  const seen = new TextDecoder().decode(new Uint8Array(trace.bytes.slice(0, arrived)), { stream: true });
  return { seen, unseen: trace.document.slice(seen.length) };
}

const TOKEN: Partial<Record<Step["kind"], string>> = {
  key: "a key",
  string: "a string",
  run: "a string",
  escape: "an escape",
  held: "a character",
  number: "a number",
  literal: "a literal",
  skip: "a skipped value"
};

/** Where a count that is not at a chunk's end leaves the parser, in a few words: inside which
 *  kind of token, by the recording's step for those bytes. */
export function stoppedIn(trace: WalkthroughTrace, arrived: number): string {
  const step = demoInside(trace, arrived);
  const token = step && TOKEN[step.kind];
  return token ? `inside ${token}` : "between tokens";
}

/** The kind of token the chunk ending at `arrived` ended inside, where the recording marks its
 *  last step as cut. None where the chunk ended on a whole token, or the count is mid-chunk. */
export function cutAt(trace: WalkthroughTrace, arrived: number): string | null {
  const step = trace.steps.find((each) => each.length > 0 && each.offset + each.length === arrived);
  return (step?.cut && TOKEN[step.kind]) || null;
}
