// The change from one beat's explanation to the next is a movement, not a cut. How long it takes
// and which way it goes are decided here.

/** How long one explanation takes to give way to the next when a beat has all the time it wants. */
export const SWAP_MS = 460;

/** The part of a beat the change may take, so the rest of the beat is the explanation at rest. */
const SHARE = 0.36;

/** The time a change takes within a beat of `beatMs`: shorter as the walkthrough is played faster. */
export function swapMs(beatMs: number): number {
  return Math.round(Math.min(SWAP_MS, Math.max(0, beatMs) * SHARE));
}

/** 1 when the walkthrough is moving on through the document, -1 when it is going back. */
export type Direction = 1 | -1;

/** The way a move from beat `from` to beat `to` goes. A move to the same beat keeps `was`. */
export function direction(from: number, to: number, was: Direction = 1): Direction {
  return to > from ? 1 : to < from ? -1 : was;
}
