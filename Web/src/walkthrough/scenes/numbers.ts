import { phaseOf } from "../lib/format";
import type { Phase } from "../lib/format";
import type { EiselLemire, NumberInfo, NumberScan, NumberWalk, SWARStep } from "../types";

// 64-bit values arrive as strings to avoid IEEE-754 precision loss.

export function parseWord(text: string): bigint {
  return text.startsWith("-") ? -BigInt(text.slice(1)) : BigInt(text);
}

export function bitsOf(word: bigint, width = 64): number[] {
  return Array.from({ length: width }, (_, i) => Number((word >> BigInt(width - 1 - i)) & 1n));
}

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

export type Tone = "sig" | "lead" | "off" | "test" | "one" | "mantissa" | "round" | "sign" | "exponent";

export function tones(of: (bit: number) => Tone): Tone[] {
  return Array.from({ length: 64 }, (_, i) => of(63 - i));
}

export const doubleTones = tones((bit) => (bit === 63 ? "sign" : bit >= MANTISSA_BITS ? "exponent" : "mantissa"));

export function magnitudeTones(e: EiselLemire, counted: boolean): Tone[] {
  return tones((bit) => (bit > 63 - e.leadingZeros ? (counted ? "lead" : "off") : "sig"));
}

export function testedBits(e: EiselLemire): number {
  return bitsOf(parseWord(e.precisionMask)).filter((bit) => bit === 1).length;
}

export function productTones(e: EiselLemire, stage: "product" | "tested" | "kept"): Tone[] {
  const tested = testedBits(e);
  return tones((bit) => {
    if (stage === "product") return "sig";
    if (stage === "tested") return bit < tested ? "test" : "sig";
    return bit < e.shift ? "off" : wideTone(bit - e.shift);
  });
}

export function wideTone(bit: number): Tone {
  if (bit > MANTISSA_BITS + 1) return "off";
  if (bit === MANTISSA_BITS + 1) return "one";
  return bit === 0 ? "round" : "mantissa";
}

export function roundedTones(e: EiselLemire): Tone[] {
  const top = MANTISSA_BITS + (e.carried ? 1 : 0);
  return tones((bit) => (bit > top ? "off" : bit === top ? "one" : "mantissa"));
}

// MARK: Frames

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

// Vector scan only runs when a full 16-byte register fits before chunk end.
export function isVectorScan(scan: NumberScan): boolean {
  return scan.from + scan.lanes.length <= scan.to;
}

export function endLane(scan: NumberScan): number {
  return scan.lanes.findIndex((lane) => lane.live && !lane.hit);
}

// MARK: The short integer

export function lanesOf(step: SWARStep, width: number): bigint[] {
  const out: bigint[] = [];
  for (let i = 0; i < step.bytes.length; i += width) {
    out.push(step.bytes.slice(i, i + width).reduceRight((sum, byte) => (sum << 8n) | BigInt(byte), 0n));
  }
  return out;
}

export function keptByte(index: number, width: number): boolean {
  return index % width < width / 2;
}

// MARK: The walk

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

// `overflowed` depends on total digit count, so it stays false until the walk finishes.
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

export function exactDeclined(info: NumberInfo): "magnitude" | "exponent" {
  return parseWord(info.magnitude) > 1n << 53n ? "magnitude" : "exponent";
}

export function plural(count: number, noun: string): string {
  return `${count} ${noun}${count === 1 ? "" : "s"}`;
}
