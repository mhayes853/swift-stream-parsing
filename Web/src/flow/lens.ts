// The lens over the current section in the top bar. Pure: where it is and how it gets there.

/** How far the page is scrolled, in pixels, before the name folds away. */
export const FOLD_AT = 60;

/** How far the lens stops short of each end of the row it slides along. */
export interface Edges {
  left: number;
  right: number;
}

/** How long each edge takes, in milliseconds: the one in front leaves first, so the lens stretches
 *  on its way like a drop being pulled. */
export const lensMove = (forward: boolean): Edges => (forward ? { left: 460, right: 240 } : { left: 240, right: 460 });
