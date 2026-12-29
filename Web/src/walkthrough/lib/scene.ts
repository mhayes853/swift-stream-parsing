import type { ComponentType } from "react";
import type { Scene, SceneKind, SceneOf, Step, WalkthroughTrace } from "../types";

export type TapeKind = "window" | "cursor" | "next";

// Half-open range of document offsets.
export interface TapeMark {
  from: number;
  to: number;
  kind: TapeKind;
}

export interface SceneFrame {
  op: string;
  note: string;
  marks: TapeMark[];
}

export interface SceneContext {
  trace: WalkthroughTrace;
  step: Step;
}

export interface SceneViewProps<K extends SceneKind> {
  scene: SceneOf<K>;
  frame: number;
  context: SceneContext;
}

export interface SceneModule<K extends SceneKind> {
  title: (scene: SceneOf<K>) => string;
  frames: (scene: SceneOf<K>, context: SceneContext) => SceneFrame[];
  View: ComponentType<SceneViewProps<K>>;
}

export type SceneRegistry = { [K in SceneKind]: SceneModule<K> };

// Empty when the scene ran over the parser's internal buffer.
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
