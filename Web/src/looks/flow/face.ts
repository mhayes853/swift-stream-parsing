// Flow's display typeface is still being chosen. The candidates, and which one a visit opens in.

export interface Face {
  id: string;
  name: string;
}

/** The first is the default: the one `tokens.css` sets. The others are restated in `look.css`
 *  behind `data-face`. */
export const FACES = [
  { id: "sora", name: "Sora" },
  { id: "grotesk", name: "Space Grotesk" },
  { id: "unbounded", name: "Unbounded" }
] as const satisfies readonly Face[];

export type FaceId = (typeof FACES)[number]["id"];

export const DEFAULT_FACE: FaceId = FACES[0].id;
/** Where the choice is remembered. */
export const FACE_KEY = "flow:face";

export function parseFace(value: string | null | undefined): FaceId | null {
  return FACES.find((face) => face.id === value)?.id ?? null;
}

/** The face to open in: the one a link names (`?face=`), else the one chosen last time, else the
 *  default. */
export function chooseFace(search: string, stored: string | null): FaceId {
  return parseFace(new URLSearchParams(search).get("face")) ?? parseFace(stored) ?? DEFAULT_FACE;
}
