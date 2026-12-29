// On a phone the stage has one height, and a drawing taller than its place there scrolls inside it.
// Stepping through such a drawing brings the row each instruction produces into view.

/** A drawing and the window it is seen through, in pixels. */
export interface Window {
  /** How far down the drawing the window is now. */
  at: number;
  height: number;
  /** The whole drawing. */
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
