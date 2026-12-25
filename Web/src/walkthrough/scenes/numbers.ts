import { phaseOf } from "../lib/format";
import type { Phase } from "../lib/format";
import type { EiselLemire, NumberInfo, NumberScan, NumberWalk, SWARStep } from "../types";

// What the four number scenes decide before anything is drawn. Every 64-bit quantity arrives as a
// string and is split with `BigInt`; nothing here computes a value the recording does not carry.

/** A recorded word, `0x…` or decimal. */
export function parseWord(text: string): bigint {
  return text.startsWith("-") ? -BigInt(text.slice(1)) : BigInt(text);
}

/** The bits of a word, most significant first. */
export function bitsOf(word: bigint, width = 64): number[] {
  return Array.from({ length: width }, (_, i) => Number((word >> BigInt(width - 1 - i)) & 1n));
}

/** A recorded hex word without its leading zeros. */
export function shortHex(text: string): string {
  return `0x${parseWord(text).toString(16).toUpperCase()}`;
}

export const EXPONENT_BITS = 11;
export const MANTISSA_BITS = 52;
export const EXPONENT_BIAS = 1023;

export interface DoubleFields {
  sign: number;
  biasedExponent: number;
  mantissa: bigint;
}

export function doubleFields(bits: string): DoubleFields {
  const word = parseWord(bits);
  return {
    sign: Number(word >> 63n),
    biasedExponent: Number((word >> BigInt(MANTISSA_BITS)) & 0x7ffn),
    mantissa: word & ((1n << BigInt(MANTISSA_BITS)) - 1n)
  };
}

/**
 * What one bit of a strip is, which is what it is coloured by:
 * - `sig`: part of the significand being scaled
 * - `lead`: a leading zero that normalising shifts out
 * - `off`: a bit the result does not use
 * - `test`: a low product bit the precision mask covers
 * - `one`: the leading one, which a `Double` does not store
 * - `mantissa`, `round`, `sign`, `exponent`: what they say
 */
export type Tone = "sig" | "lead" | "off" | "test" | "one" | "mantissa" | "round" | "sign" | "exponent";

/** One tone per bit, most significant first, from a function of the bit's position. */
export function tones(of: (bit: number) => Tone): Tone[] {
  return Array.from({ length: 64 }, (_, i) => of(63 - i));
}

export const doubleTones = tones((bit) => (bit === 63 ? "sign" : bit >= MANTISSA_BITS ? "exponent" : "mantissa"));

/** The magnitude as it is loaded, and once its leading zeros have been counted. */
export function magnitudeTones(e: EiselLemire, counted: boolean): Tone[] {
  return tones((bit) => (bit > 63 - e.leadingZeros ? (counted ? "lead" : "off") : "sig"));
}

/** The number of low product bits the precision mask covers. */
export function testedBits(e: EiselLemire): number {
  return bitsOf(parseWord(e.precisionMask)).filter((bit) => bit === 1).length;
}

/** The product's high word: whole, then with the bits under the mask, then with the bits the
 *  shift keeps. The kept bits have the tones they carry down to the finished `Double`. */
export function productTones(e: EiselLemire, stage: "product" | "tested" | "kept"): Tone[] {
  const tested = testedBits(e);
  return tones((bit) => {
    if (stage === "product") return "sig";
    if (stage === "tested") return bit < tested ? "test" : "sig";
    return bit < e.shift ? "off" : wideTone(bit - e.shift);
  });
}

/** `mantissaWide`: the leading one, 52 mantissa bits, and one more to round with. */
export function wideTone(bit: number): Tone {
  if (bit > MANTISSA_BITS + 1) return "off";
  if (bit === MANTISSA_BITS + 1) return "one";
  return bit === 0 ? "round" : "mantissa";
}

/** `mantissaRounded`: the leading one and the 52 bits below it, already in the `Double`'s columns.
 *  A carry out of rounding puts the leading one a bit higher. */
export function roundedTones(e: EiselLemire): Tone[] {
  const top = MANTISSA_BITS + (e.carried ? 1 : 0);
  return tones((bit) => (bit > top ? "off" : bit === top ? "one" : "mantissa"));
}

// MARK: Frames

/** Frames by name, so a row says which frame computes it rather than at which index. */
export interface Timeline<Name extends string> {
  names: Name[];
  at: (name: Name) => number;
  phase: (name: Name, frame: number) => Phase;
  reached: (name: Name, frame: number) => boolean;
}

export function timeline<Name extends string>(names: Name[]): Timeline<Name> {
  // A frame this variant does not have is never reached.
  const at = (name: Name) => {
    const index = names.indexOf(name);
    return index === -1 ? Infinity : index;
  };
  return {
    names,
    at,
    phase: (name, frame) => phaseOf(at(name), frame),
    reached: (name, frame) => at(name) <= frame
  };
}

export type EiselFrame =
  | "magnitude" | "clz" | "lsl" | "table" | "multiply" | "test" | "second" | "shift" | "round" | "power" | "fields";

export function eiselTimeline(e: EiselLemire): Timeline<EiselFrame> {
  return timeline<EiselFrame>([
    "magnitude", "clz", "lsl", "table", "multiply", "test",
    ...(e.secondMultiply ? (["second"] as const) : []),
    "shift", "round", "power", "fields"
  ]);
}

// MARK: The number run

/** The sixteen-byte loop runs only while a whole register fits before the chunk's end; under that
 *  the run is finished a byte at a time and the tables are not read. */
export function isVectorScan(scan: NumberScan): boolean {
  return scan.from + scan.lanes.length <= scan.to;
}

/** The lane of the byte that ends the run, or -1 when no recorded lane does. */
export function endLane(scan: NumberScan): number {
  return scan.lanes.findIndex((lane) => lane.live && !lane.hit);
}

// MARK: The short integer

/** The little-endian lanes of `width` bytes a recorded word holds. */
export function lanesOf(step: SWARStep, width: number): bigint[] {
  const out: bigint[] = [];
  for (let i = 0; i < step.bytes.length; i += width) {
    out.push(step.bytes.slice(i, i + width).reduceRight((sum, byte) => (sum << 8n) | BigInt(byte), 0n));
  }
  return out;
}

/** The bytes the next stage's mask keeps: the low half of each `width`-byte lane. */
export function keptByte(index: number, width: number): boolean {
  return index % width < width / 2;
}

// MARK: The walk

/** Which segment each character of the token is in. */
export function segmentOf(walk: NumberWalk): number[] {
  return Array.from({ length: walk.text.length }, (_, i) =>
    walk.segments.findIndex((s) => i >= s.from - walk.segments[0].from && i < s.from - walk.segments[0].from + s.length)
  );
}

export function flagsOf(info: NumberInfo): { name: string; on: boolean }[] {
  return [
    { name: "negative", on: info.negative },
    { name: "fraction", on: info.fraction },
    { name: "exponent", on: info.hasExponent },
    { name: "overflowed", on: info.overflowed }
  ];
}

/** The flags the walk has set once `reached` of its segments have been read. `overflowed` is
 *  decided from the digit count, so it is only known with the finished `NumberInfo`. */
export function walkedInfo(walk: NumberWalk, reached: number): NumberInfo {
  if (reached > walk.segments.length) return walk.info;
  const roles = walk.segments.slice(0, reached).map((segment) => segment.role);
  return {
    ...walk.info,
    negative: roles.includes("sign"),
    fraction: roles.includes("point"),
    hasExponent: roles.includes("exponentMark"),
    overflowed: false
  };
}

/** Why Clinger's exact path passed on this number. */
export function exactDeclined(info: NumberInfo): "magnitude" | "exponent" {
  return parseWord(info.magnitude) > 1n << 53n ? "magnitude" : "exponent";
}

export function plural(count: number, noun: string): string {
  return `${count} ${noun}${count === 1 ? "" : "s"}`;
}
