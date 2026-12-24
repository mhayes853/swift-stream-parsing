import type { SceneContext } from "../lib/scene";
import type { Escape, Scene, SceneOf, StringRun, UTF8 } from "../types";

// What the three string scenes work out from the recording before drawing it.

/** `ldr`, three compares, `orr`, and the hit or the accumulator. */
export const FRAMES_PER_BLOCK = 6;

/** The first frame of each part of a run's drawing. */
export interface RunPlan {
  blocks: number[];
  /** -1 when the run ended inside a block or at its edge, so no byte was tested on its own. */
  tail: number;
  last: number;
}

export function runPlan(run: StringRun): RunPlan {
  if (run.peeled) return { blocks: [], tail: -1, last: 0 };
  const blocks = run.blocks.map((_, i) => i * FRAMES_PER_BLOCK);
  const after = run.blocks.length * FRAMES_PER_BLOCK;
  const tail = run.tail.length > 0 ? after : -1;
  return { blocks, tail, last: tail === -1 ? Math.max(after - 1, 0) : tail };
}

export function plural(count: number, noun: string): string {
  return `${count} ${noun}${count === 1 ? "" : "s"}`;
}

export const stopNames: Record<StringRun["stoppedOn"], string> = {
  quote: "quote",
  backslash: "backslash",
  control: "control byte",
  chunkEnd: "end of chunk"
};

/** The byte that ended the run, read out of the document; the recording does not repeat it for a
 *  run that ended on its first byte. */
export function stopByte(scene: SceneOf<"stringRun">, context: SceneContext): number | undefined {
  if (scene.origin === undefined || scene.stringRun.stoppedOn === "chunkEnd") return undefined;
  return context.trace.bytes[scene.origin + scene.stringRun.end];
}

/** The lane the UTF-8 scene works through class by class: the first one where a class survives
 *  the AND, or else the first continuation byte, or else lane 0. */
export function focusLane(utf8: UTF8): number {
  const surviving = utf8.lanes.findIndex((lane) => lane.live && lane.special !== 0);
  if (surviving !== -1) return surviving;
  const continuation = utf8.lanes.findIndex((lane) => lane.live && lane.role === "continuation");
  return Math.max(continuation, 0);
}

/** Bytes at the end of the scanned run that the validator was not given, because the chunk ended
 *  inside their character. The run itself is the string-run scene recorded over the same step. */
export function heldBytes(scene: SceneOf<"utf8">, siblings: Scene[]): number {
  const u = scene.utf8;
  // A full block says nothing about where the run ends.
  if (u.length >= 16) return 0;
  const run = siblings.find((s): s is SceneOf<"stringRun"> => s.kind === "stringRun" && s.stringRun.from === u.from);
  return run ? Math.max(run.stringRun.end - u.from - u.length, 0) : 0;
}

/** A UTF-8 byte as its marker bits and the scalar's bits it carries. */
export function splitByte(byte: number): { marker: string; payload: string } {
  const bits = byte.toString(2).padStart(8, "0");
  const marker = byte < 0x80 ? 1 : byte < 0xc0 ? 2 : byte < 0xe0 ? 3 : byte < 0xf0 ? 4 : 5;
  return { marker: bits.slice(0, marker), payload: bits.slice(marker) };
}

/** Which bytes of an escape's source are hex digits, and which digit of which quad each one is. */
export function digitAt(escape: Escape, index: number): { quad: number; digit: number } | undefined {
  if (escape.form === "simple") return undefined;
  const quad = Math.floor(index / 6);
  const digit = (index % 6) - 2;
  return digit >= 0 && quad < escape.quads.length ? { quad, digit } : undefined;
}

/** The source byte that the next chunk began at, when the escape was cut. */
export function cutAt(scene: SceneOf<"escape">, context: SceneContext): number | undefined {
  if (scene.origin === undefined || scene.escape.fused) return undefined;
  const origin = scene.origin;
  const chunk = context.trace.chunks.find((c) => c.offset > origin && c.offset < origin + scene.escape.source.length);
  return chunk ? chunk.offset - origin : undefined;
}
