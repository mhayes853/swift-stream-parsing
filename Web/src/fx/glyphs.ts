import type { Arrival } from "../lib/look";

// How a heading's text comes onto the page. Pure: what each character shows a given time after
// the text started arriving.

export interface Glyph {
  char: string;
  /** Its place in the text, spaces counted. */
  index: number;
  /** The first byte of its UTF-8 encoding, as two hex digits. */
  hex: string;
  /** How many bytes encode it. */
  bytes: number;
}

const encoder = new TextEncoder();

/** The text as words of characters. Spaces separate words and are counted but not returned. */
export function glyphWords(text: string): Glyph[][] {
  const words: Glyph[][] = [[]];
  let index = 0;
  for (const char of text) {
    if (char === " ") {
      words.push([]);
    } else {
      const encoded = encoder.encode(char);
      words[words.length - 1].push({ char, index, hex: encoded[0].toString(16).toUpperCase().padStart(2, "0"), bytes: encoded.length });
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

export type GlyphState = { state: "pending" } | { state: "noise"; glyph: string } | { state: "in"; caret: boolean };

/** What the character at `index` shows `ms` after its text started arriving at `rate` characters
 *  a second. `type` puts characters down one after another with a caret on the newest; `decode`
 *  runs noise through each place just ahead of the character that lands there. */
export function glyphState(mode: Arrival, index: number, ms: number, rate: number): GlyphState {
  if (mode === "plain") return { state: "in", caret: false };
  const lands = (index / rate) * 1000;
  if (mode === "type") {
    if (ms < lands) return { state: "pending" };
    return { state: "in", caret: ms < lands + 1000 / rate };
  }
  if (ms >= lands + NOISE_MS) return { state: "in", caret: false };
  if (ms < lands) return { state: "pending" };
  const frame = Math.floor(ms / NOISE_FRAME_MS);
  return { state: "noise", glyph: NOISE[(index * 7 + frame * 13 + ((index * frame) % 5)) % NOISE.length] };
}

/** When the whole text is in. */
export function arrivalDuration(mode: Arrival, length: number, rate: number): number {
  if (mode === "plain") return 0;
  return (length / rate) * 1000 + (mode === "decode" ? NOISE_MS : 0);
}
