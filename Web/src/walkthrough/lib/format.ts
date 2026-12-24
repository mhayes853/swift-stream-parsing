// How a byte, a word and a row of lanes are written. Shared by the tape and every scene.

/** One printable character for a byte: the ASCII character, or a stand-in for one that has none. */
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

/** The bytes of a little-endian load, written as the word they make. */
export function wordHex(bytes: number[]): string {
  return bytes.map(hex).reverse().join("");
}

/**
 * One glyph per byte of UTF-8 text. A multi-byte character is drawn on its lead byte and its
 * continuation bytes are drawn as dots, so the tape shows `é` where the document has it and still
 * has one cell per byte.
 */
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

/** A row that is produced at `row` is `future` before it, `now` on it and `past` after. */
export function phaseOf(row: number, current: number): Phase {
  if (row < current) return "past";
  if (row === current) return "now";
  return "future";
}

/** One lane of a register row. */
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

/** Which lanes differ from the row before; used to pulse a register that is updated in place. */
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

/**
 * The lane of the first set byte in a sixteen-lane mask, the way the kernels find it without a
 * movemask: count trailing zeros in each 64-bit half and take the high half only when the low
 * one had no hit. Bit 6 of the low count is set exactly when the low word was empty.
 */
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
