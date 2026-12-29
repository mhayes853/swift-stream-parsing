import type { Step, ValueMember, WalkthroughTrace } from "../walkthrough/types";

// The count of bytes in is the only state. Everything drawn is read off the recording at it.

export interface DemoFrame {
  arrived: number;
  chunk: number;
  /** Stopped where a chunk ends, or before the first byte: nothing is mid-flight. */
  waiting: boolean;
  done: boolean;
}

export function frameAt(trace: WalkthroughTrace, arrived: number): DemoFrame {
  const total = trace.bytes.length;
  const count = Math.min(Math.max(Math.floor(arrived), 0), total);
  const chunk = trace.chunks.find((each) => count <= each.offset + each.length) ?? trace.chunks[trace.chunks.length - 1];
  const done = count === total;
  return { arrived: count, chunk: chunk.index, waiting: !done && (count === 0 || count === chunk.offset + chunk.length), done };
}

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

/** Null where the chunk ended on a whole token, or the count is mid-chunk. */
export function cutAt(trace: WalkthroughTrace, arrived: number): string | null {
  const step = trace.steps.find((each) => each.length > 0 && each.offset + each.length === arrived);
  return (step?.cut && TOKEN[step.kind]) || null;
}
