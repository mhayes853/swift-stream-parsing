import type { Step, WalkthroughTrace } from "../types";

// What the parser has and has not seen of the document at a step. The tape draws the whole
// document from the start, so the part that has not arrived yet has to look like it.

/**
 * - `pending`: in a chunk that has not been passed to `parse` yet
 * - `arriving`: in the chunk this step hands over
 * - `ahead`: arrived, not consumed
 * - `now`: consumed by this step
 * - `done`: consumed by an earlier one
 */
export type ByteState = "pending" | "arriving" | "ahead" | "now" | "done";

/** One past the last byte the parser has been given by the time `step` runs. */
export function arrivedEnd(trace: WalkthroughTrace, step: Step): number {
  const chunk = trace.chunks[step.chunk];
  return chunk ? chunk.offset + chunk.length : trace.bytes.length;
}

export function byteStates(trace: WalkthroughTrace, step: Step): ByteState[] {
  const end = arrivedEnd(trace, step);
  const chunk = trace.chunks[step.chunk];
  const arriving = step.kind === "chunk" && chunk !== undefined;
  const from = step.offset;
  const to = step.offset + step.length;
  return trace.bytes.map((_, offset) => {
    if (offset >= end) return "pending";
    if (offset >= from && offset < to) return "now";
    if (offset < from) return "done";
    return arriving && offset >= chunk.offset ? "arriving" : "ahead";
  });
}

/** Offsets at which a new chunk begins, other than 0. */
export function chunkStarts(trace: WalkthroughTrace): Map<number, number> {
  return new Map(trace.chunks.map((chunk) => [chunk.offset, chunk.index]));
}
