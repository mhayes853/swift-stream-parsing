import type { ValueMember, WalkthroughTrace } from "../walkthrough/types";

// The hero's loop: the recording played at reading speed. Bytes appear a chunk at a time, there
// is a pause where the next chunk has not arrived, and the value shown at any moment is the one
// the recording holds for the last step whose bytes are all on screen.

export interface DemoTiming {
  /** How long each byte of a chunk takes to appear. */
  byteMs: number;
  /** The wait between chunks. */
  pauseMs: number;
  /** How long the finished value stays up before the loop restarts. */
  holdMs: number;
}

export const DEMO_TIMING: DemoTiming = { byteMs: 15, pauseMs: 620, holdMs: 3200 };

export interface DemoFrame {
  /** Bytes of the document on screen. */
  arrived: number;
  /** The chunk being shown or, in a pause, the one that just finished. */
  chunk: number;
  /** In the wait before the next chunk. */
  waiting: boolean;
  /** Every chunk has arrived. */
  done: boolean;
}

export function demoDuration(trace: WalkthroughTrace, timing: DemoTiming = DEMO_TIMING): number {
  return trace.bytes.length * timing.byteMs + (trace.chunks.length - 1) * timing.pauseMs + timing.holdMs;
}

/** Where the loop is `ms` after it started. Past the end it wraps. */
export function demoFrame(trace: WalkthroughTrace, ms: number, timing: DemoTiming = DEMO_TIMING): DemoFrame {
  let t = ((ms % demoDuration(trace, timing)) + demoDuration(trace, timing)) % demoDuration(trace, timing);
  for (const chunk of trace.chunks) {
    const typing = chunk.length * timing.byteMs;
    if (t < typing) {
      return { arrived: chunk.offset + Math.floor(t / timing.byteMs) + 1, chunk: chunk.index, waiting: false, done: false };
    }
    t -= typing;
    const last = chunk.index === trace.chunks.length - 1;
    if (last) break;
    if (t < timing.pauseMs) {
      return { arrived: chunk.offset + chunk.length, chunk: chunk.index, waiting: true, done: false };
    }
    t -= timing.pauseMs;
  }
  return { arrived: trace.bytes.length, chunk: trace.chunks.length - 1, waiting: false, done: true };
}

/** The last frame, for when nothing is allowed to move. */
export function demoEnd(trace: WalkthroughTrace): DemoFrame {
  return { arrived: trace.bytes.length, chunk: trace.chunks.length - 1, waiting: false, done: true };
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

/** The document split at a byte count, on a character boundary: what has arrived and what has
 *  not. A character the count cuts through is not shown until all of it is in. */
export function splitDocument(trace: WalkthroughTrace, arrived: number): { seen: string; unseen: string } {
  const seen = new TextDecoder().decode(new Uint8Array(trace.bytes.slice(0, arrived)), { stream: true });
  return { seen, unseen: trace.document.slice(seen.length) };
}
