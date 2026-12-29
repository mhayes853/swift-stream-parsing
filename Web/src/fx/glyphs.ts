export interface Glyph {
  char: string;
  /** Its place in the text, spaces counted. */
  index: number;
}

export function glyphWords(text: string): Glyph[][] {
  const words: Glyph[][] = [[]];
  let index = 0;
  for (const char of text) {
    if (char === " ") {
      words.push([]);
    } else {
      words[words.length - 1].push({ char, index });
    }
    index += 1;
  }
  return words.filter((word) => word.length > 0);
}

const NOISE = '0123456789ABCDEF{}[]:,"';
export const NOISE_MS = 280;
const NOISE_FRAME_MS = 48;

/** How many characters arrive in a second. */
export const ARRIVAL_RATE = 48;

export type GlyphState = { state: "pending" } | { state: "noise"; glyph: string } | { state: "in" };

export function glyphState(index: number, ms: number): GlyphState {
  const lands = (index / ARRIVAL_RATE) * 1000;
  if (ms >= lands + NOISE_MS) return { state: "in" };
  if (ms < lands) return { state: "pending" };
  const frame = Math.floor(ms / NOISE_FRAME_MS);
  return { state: "noise", glyph: NOISE[(index * 7 + frame * 13 + ((index * frame) % 5)) % NOISE.length] };
}

export function arrivalDuration(length: number): number {
  return (length / ARRIVAL_RATE) * 1000 + NOISE_MS;
}
