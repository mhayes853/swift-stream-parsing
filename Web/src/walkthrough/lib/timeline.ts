import type { Scene, Step, WalkthroughTrace } from "../types";

// The walkthrough is one list of beats. In the overview a beat is a whole scene, drawn finished;
// stepping in splits each scene into its frames. Both lists are derived from the same trace, so
// switching between them keeps the place.

export interface Beat {
  step: number;
  /** Index into the step's scenes, or -1 for a step that ran no kernel. */
  scene: number;
  /** The frame drawn, and how many the scene has. */
  frame: number;
  frames: number;
}

export type FrameCount = (scene: Scene, step: Step) => number;

export function beats(trace: WalkthroughTrace, frameCount: FrameCount, detail: boolean): Beat[] {
  const out: Beat[] = [];
  for (const step of trace.steps) {
    if (step.scenes.length === 0) {
      out.push({ step: step.index, scene: -1, frame: 0, frames: 1 });
      continue;
    }
    step.scenes.forEach((scene, index) => {
      const frames = Math.max(1, frameCount(scene, step));
      if (detail) {
        for (let frame = 0; frame < frames; frame++) out.push({ step: step.index, scene: index, frame, frames });
      } else {
        out.push({ step: step.index, scene: index, frame: frames - 1, frames });
      }
    });
  }
  return out;
}

/** The beat to show after switching lists: the same scene, at its first frame when stepping in. */
export function locate(list: Beat[], at: { step: number; scene: number }): number {
  const exact = list.findIndex((b) => b.step === at.step && b.scene === at.scene);
  if (exact !== -1) return exact;
  const step = list.findIndex((b) => b.step === at.step);
  return step === -1 ? 0 : step;
}

/** A place in the walkthrough written into a link: `?step=38&scene=0`, and `&frame=3` to open it
 *  stepped in. */
export interface Start {
  step: number;
  scene: number;
  frame?: number;
}

export function startFrom(search: string): Start | null {
  const query = new URLSearchParams(search);
  const number = (name: string) => {
    const text = query.get(name);
    const value = text === null ? NaN : Number(text);
    return Number.isInteger(value) && value >= 0 ? value : undefined;
  };
  const step = number("step");
  if (step === undefined) return null;
  return { step, scene: number("scene") ?? 0, frame: number("frame") };
}

/** The beat a link names, in a list built with `detail` set when the link has a frame. */
export function locateStart(list: Beat[], start: Start): number {
  const exact = list.findIndex((b) => b.step === start.step && b.scene === start.scene && b.frame === (start.frame ?? b.frame));
  return exact !== -1 ? exact : locate(list, start);
}

/** The first beat of the step after `index`'s, or the last beat when there is none. */
export function nextStep(list: Beat[], index: number): number {
  const step = list[index]?.step ?? 0;
  const next = list.findIndex((b, i) => i > index && b.step !== step);
  return next === -1 ? list.length - 1 : next;
}

/** The first beat of this step, or of the step before when already on it. */
export function previousStep(list: Beat[], index: number): number {
  const step = list[index]?.step ?? 0;
  const first = list.findIndex((b) => b.step === step);
  if (first < index) return first;
  const before = list[first - 1]?.step;
  return before === undefined ? 0 : list.findIndex((b) => b.step === before);
}

export interface ChunkSegment {
  chunk: number;
  /** Beat indices, half-open. */
  from: number;
  to: number;
}

/** Where each `parse` call sits on the scrubber. The closing `finish()` is its own segment. */
export function chunkSegments(trace: WalkthroughTrace, list: Beat[]): ChunkSegment[] {
  const out: ChunkSegment[] = [];
  list.forEach((beat, index) => {
    const chunk = trace.steps[beat.step].chunk;
    const last = out[out.length - 1];
    if (last && last.chunk === chunk) last.to = index + 1;
    else out.push({ chunk, from: index, to: index + 1 });
  });
  return out;
}

/** The step that consumes the byte at `offset`: the last one whose span covers it. */
export function stepAtOffset(trace: WalkthroughTrace, offset: number): number | undefined {
  let found: number | undefined;
  for (const step of trace.steps) {
    if (offset >= step.offset && offset < step.offset + step.length) found = step.index;
  }
  return found;
}
