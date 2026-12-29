import type { TapeMark } from "./scene";
import type { Step, WalkthroughTrace } from "../types";

export type ByteState = "pending" | "arriving" | "ahead" | "now" | "done";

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

export function chunkStarts(trace: WalkthroughTrace): Map<number, number> {
  return new Map(trace.chunks.map((chunk) => [chunk.offset, chunk.index]));
}

export function tapeFocus(step: Step, marks: readonly TapeMark[]): number {
  // Anchor chunk arrivals at their start so long chunks don't bounce the scroll.
  if (step.kind === "chunk") return step.offset;
  const range = marks.find((mark) => mark.kind === "cursor") ?? marks.find((mark) => mark.kind === "window");
  return range ? (range.from + range.to) / 2 : step.offset + step.length / 2;
}
