export interface Window {
  at: number;
  height: number;
  content: number;
}

const MARGIN = 12;

export function followTo(window: Window, top: number, bottom: number): number {
  const { at, height, content } = window;
  if (top - MARGIN >= at && bottom + MARGIN <= at + height) return at;
  const fits = bottom - top + 2 * MARGIN <= height;
  const target = fits ? (top + bottom - height) / 2 : top - MARGIN;
  return Math.round(Math.max(0, Math.min(target, content - height)));
}
