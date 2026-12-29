export const SWAP_MS = 460;

const SHARE = 0.36;

export function swapMs(beatMs: number): number {
  return Math.round(Math.min(SWAP_MS, Math.max(0, beatMs) * SHARE));
}

export type Direction = 1 | -1;

export function direction(from: number, to: number, was: Direction = 1): Direction {
  return to > from ? 1 : to < from ? -1 : was;
}
