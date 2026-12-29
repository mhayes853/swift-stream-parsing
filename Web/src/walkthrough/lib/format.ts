export function glyph(byte: number): string {
  switch (byte) {
    case 0x20: return "␣";
    case 0x09: return "⇥";
    case 0x0a: return "⏎";
    case 0x0d: return "⏎";
    default:
      if (byte < 0x20) return "␀";
      if (byte > 0x7e) return "·";
      return String.fromCharCode(byte);
  }
}

export function hex(byte: number): string {
  return byte.toString(16).toUpperCase().padStart(2, "0");
}

export function wordHex(bytes: number[]): string {
  return bytes.map(hex).reverse().join("");
}

// Place multibyte glyphs on their lead byte and `·` on continuations to keep one cell per byte.
export function utf8Glyphs(bytes: number[]): string[] {
  const out: string[] = [];
  const decoder = new TextDecoder("utf-8", { fatal: true });
  let i = 0;
  while (i < bytes.length) {
    const lead = bytes[i];
    const length = lead < 0x80 ? 1 : lead >= 0xf0 ? 4 : lead >= 0xe0 ? 3 : lead >= 0xc0 ? 2 : 1;
    if (length === 1 || i + length > bytes.length) {
      out.push(glyph(lead));
      i += 1;
      continue;
    }
    let text: string;
    try {
      text = decoder.decode(new Uint8Array(bytes.slice(i, i + length)));
    } catch {
      out.push(glyph(lead));
      i += 1;
      continue;
    }
    out.push(text);
    for (let k = 1; k < length; k++) out.push("·");
    i += length;
  }
  return out;
}

export type Phase = "past" | "now" | "future";

export function phaseOf(row: number, current: number): Phase {
  if (row < current) return "past";
  if (row === current) return "now";
  return "future";
}

export interface Cell {
  text: string;
  sub?: string;
  on?: boolean;
  dim?: boolean;
  tone?: string;
  marked?: boolean;
  changed?: boolean;
  title?: string;
}

export function byteCells(bytes: number[], options: { live?: (lane: number) => boolean } = {}): Cell[] {
  return bytes.map((byte, lane) => ({
    text: glyph(byte),
    sub: hex(byte),
    dim: options.live ? !options.live(lane) : false,
    title: `0x${hex(byte)}`
  }));
}

export function maskCells(mask: boolean[], tone?: string): Cell[] {
  return mask.map((on) => ({ text: on ? "FF" : "00", on, tone }));
}

export function diff(now: number[], before: number[] | undefined): boolean[] {
  return now.map((value, i) => before !== undefined && before[i] !== value);
}

export interface FirstHit {
  low: number[];
  high: number[];
  lowCount: number;
  highCount: number;
  lowEmpty: number;
  lane: number;
}

// Mirrors the kernels' movemask-free hit search: count trailing zeros per 64-bit half;
// bit 6 of `lowCount` is 1 iff the low half had no hit.
export function firstHit(hit: boolean[]): FirstHit {
  const bytes = hit.map((on) => (on ? 0xff : 0x00));
  const low = bytes.slice(0, 8);
  const high = bytes.slice(8, 16);
  const trailingZeros = (word: number[]) => {
    const i = word.findIndex((b) => b !== 0);
    return i === -1 ? 64 : i * 8;
  };
  const lowCount = trailingZeros(low);
  const highCount = trailingZeros(high);
  const lowEmpty = lowCount >> 6;
  return { low, high, lowCount, highCount, lowEmpty, lane: (lowCount >> 3) + (lowEmpty ? highCount >> 3 : 0) };
}
