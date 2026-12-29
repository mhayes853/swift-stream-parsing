export const SWAP_MS = 460;

/** The part of a beat the change may take, so the rest of the beat is the explanation at rest. */
const SHARE = 0.36;

export function swapMs(beatMs: number): number {
  return Math.round(Math.min(SWAP_MS, Math.max(0, beatMs) * SHARE));
}

/** 1 when the walkthrough is moving on through the document, -1 when it is going back. */
export type Direction = 1 | -1;

export function direction(from: number, to: number, was: Direction = 1): Direction {
  return to > from ? 1 : to < from ? -1 : was;
}
