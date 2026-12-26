import type { ComponentType } from "react";
import type { Scene, SceneKind, SceneOf, Step, WalkthroughTrace } from "../types";

// What a scene has to supply. A scene is one kernel running over one stretch of bytes; it is drawn
// one frame at a time, and each frame names itself and marks the bytes it touches.

export type TapeKind = "window" | "cursor" | "next";

/** A half-open range of *document* offsets. */
export interface TapeMark {
  from: number;
  to: number;
  kind: TapeKind;
}

export interface SceneFrame {
  /** The instruction or the operation this frame performs, as it would be written: `cmeq`, `tbl`. */
  op: string;
  /** One sentence: what changed. */
  note: string;
  marks: TapeMark[];
}

export interface SceneContext {
  trace: WalkthroughTrace;
  step: Step;
}

export interface SceneViewProps<K extends SceneKind> {
  scene: SceneOf<K>;
  /** Index into `frames(scene, context)`; every row at or before it has been computed. */
  frame: number;
  context: SceneContext;
}

export interface SceneModule<K extends SceneKind> {
  /** The name on the scene's tab: the shipped function, or two words for what it is. */
  title: (scene: SceneOf<K>) => string;
  frames: (scene: SceneOf<K>, context: SceneContext) => SceneFrame[];
  View: ComponentType<SceneViewProps<K>>;
}

export type SceneRegistry = { [K in SceneKind]: SceneModule<K> };

/** Marks a range of a scene's own offsets, which is nothing when the scene ran over the parser's
 *  buffer and so has no place in the document. */
export function mark(scene: Scene, from: number, to: number, kind: TapeKind): TapeMark[] {
  if (scene.origin === undefined || to <= from) return [];
  return [{ from: scene.origin + from, to: scene.origin + to, kind }];
}

export function tapeKindAt(offset: number, marks: TapeMark[]): TapeKind | undefined {
  let out: TapeKind | undefined;
  for (const m of marks) {
    if (offset >= m.from && offset < m.to) out = m.kind;
  }
  return out;
}
