export const FOLD_AT = 60;

export interface Edges {
  left: number;
  right: number;
}

// Leading edge transitions faster so the lens stretches in the direction of motion.
export const lensMove = (forward: boolean): Edges => (forward ? { left: 460, right: 240 } : { left: 240, right: 460 });
