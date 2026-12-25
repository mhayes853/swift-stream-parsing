// How a heading's text comes onto the page. Pure: what each character shows a given time after
// the text started arriving.

export interface Glyph {
  char: string;
  /** Its place in the text, spaces counted. */
  index: number;
}

/** The text as words of characters. Spaces separate words and are counted but not returned. */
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

/** What stands in for a character before it resolves. */
const NOISE = '0123456789ABCDEF{}[]:,"';
/** How long a character shows noise before it resolves, in milliseconds. */
export const NOISE_MS = 280;
const NOISE_FRAME_MS = 48;

/** How many characters arrive in a second. */
export const ARRIVAL_RATE = 48;

export type GlyphState = { state: "pending" } | { state: "noise"; glyph: string } | { state: "in" };

/** What the character at `index` shows `ms` after its text started arriving: nothing, then noise
 *  running through its place, then itself. */
export function glyphState(index: number, ms: number): GlyphState {
  const lands = (index / ARRIVAL_RATE) * 1000;
  if (ms >= lands + NOISE_MS) return { state: "in" };
  if (ms < lands) return { state: "pending" };
  const frame = Math.floor(ms / NOISE_FRAME_MS);
  return { state: "noise", glyph: NOISE[(index * 7 + frame * 13 + ((index * frame) % 5)) % NOISE.length] };
}

/** When the whole of a text `length` characters long is in. */
export function arrivalDuration(length: number): number {
  return (length / ARRIVAL_RATE) * 1000 + NOISE_MS;
}
