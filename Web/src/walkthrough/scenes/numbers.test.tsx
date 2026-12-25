import { render } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { walkthrough as trace } from "../../test/fixtures";
import type { SceneContext } from "../lib/scene";
import type { Conversion, EiselLemire, SceneKind, SceneOf, Step } from "../types";
import { conversion } from "./conversion";
import {
  bitsOf, doubleFields, doubleTones, eiselTimeline, endLane, exactDeclined, isVectorScan, lanesOf, magnitudeTones,
  parseWord, productTones, roundedTones, segmentOf, shortHex, testedBits, tones, walkedInfo, wideTone
} from "./numbers";
import { numberScan } from "./numberScan";
import { numberWalk } from "./numberWalk";
import { shortInteger } from "./shortInteger";

function recorded<K extends SceneKind>(kind: K): { step: Step; scene: SceneOf<K>; context: SceneContext }[] {
  return trace.steps.flatMap((step) =>
    step.scenes
      .filter((scene): scene is SceneOf<K> => scene.kind === kind)
      .map((scene) => ({ step, scene, context: { trace, step } }))
  );
}

const eisel = () => {
  const found = recorded("conversion").find(({ scene }) => scene.conversion.eiselLemire);
  if (!found?.scene.conversion.eiselLemire) throw new Error("the recording has no Eisel-Lemire conversion");
  return { ...found, e: found.scene.conversion.eiselLemire };
};

const count = <T,>(items: T[], item: T) => items.filter((each) => each === item).length;

describe("splitting words", () => {
  it("reads hex and decimal past 2^53", () => {
    expect(parseWord("0xFFFFFFFFFFFFFFFF")).toBe(2n ** 64n - 1n);
    expect(parseWord("98765432109876543")).toBe(98765432109876543n);
    expect(parseWord("-25")).toBe(-25n);
    expect(shortHex("0x001F9ADD3C1BE9B8")).toBe("0x1F9ADD3C1BE9B8");
  });

  it("puts bit 63 first", () => {
    const bits = bitsOf(1n << 63n | 1n);
    expect(bits).toHaveLength(64);
    expect([bits[0], bits[1], bits[63]]).toEqual([1, 0, 1]);
  });

  it("splits a double into its fields", () => {
    expect(doubleFields("0xC004000000000000")).toEqual({ sign: 1, biasedExponent: 1024, mantissa: 1n << 50n });
    expect([count(doubleTones, "sign"), count(doubleTones, "exponent"), count(doubleTones, "mantissa")]).toEqual([1, 11, 52]);
  });
});

describe("number run", () => {
  it.each(recorded("numberScan").map((r) => [r.step.index, r] as const))("step %i", (_, { scene, context }) => {
    const n = scene.numberScan;
    const vector = isVectorScan(n);
    // A register is loaded only when all sixteen lanes had arrived.
    expect(vector).toBe(n.lanes.every((lane) => lane.live));
    const frames = numberScan.frames(scene, context);
    expect(frames).toHaveLength((vector ? 5 : 1) + (n.cut ? 1 : 0));
    const origin = scene.origin!;
    expect(frames[frames.length - 1].marks).toEqual([
      { from: origin + n.from, to: origin + n.end, kind: "cursor" },
      { from: origin + n.end, to: origin + n.end + 1, kind: "next" }
    ]);
    expect(endLane(n)).toBe(n.cut ? -1 : n.end - n.from);
  });

  it("shows the parser's buffer when the chunk cut the token", () => {
    const { scene, context } = recorded("numberScan").find(({ scene }) => scene.numberScan.cut)!;
    const n = scene.numberScan;
    expect(context.trace.chunks[context.step.chunk].after.buffer).toEqual(
      n.lanes.slice(0, n.end - n.from).map((lane) => lane.byte)
    );
    const { getByText } = render(<numberScan.View scene={scene} frame={1} context={context} />);
    expect(getByText("kept by the parser")).toBeTruthy();
  });
});

describe("short integer", () => {
  it.each(recorded("shortInteger").map((r) => [r.step.index, r] as const))("step %i", (_, { scene, context }) => {
    const s = scene.shortInteger;
    const frames = shortInteger.frames(scene, context);
    expect(frames.map((f) => f.op)).toEqual(["ldur", "and", "sub", "tst", "mul", "mul", "mul"]);
    const end = scene.origin! + s.loadFrom + 8;
    expect(frames[0].marks).toEqual([
      { from: end - 8, to: end, kind: "window" },
      { from: end - s.digitCount, to: end, kind: "cursor" }
    ]);
    // Reading the stages' kept halves as numbers gives the recorded value.
    const step = (label: string) => s.steps.find((each) => each.label === label)!;
    const pairs = lanesOf(step("pairs"), 2).map((lane) => lane & 0xffn);
    const quads = lanesOf(step("quads"), 4).map((lane) => lane & 0xffffn);
    expect(pairs.reduce((sum, pair) => sum * 100n + pair, 0n)).toBe(BigInt(s.value));
    expect(quads[0] * 10000n + quads[1]).toBe(BigInt(s.value));
    expect(lanesOf(step("value"), 8)).toEqual([BigInt(s.value)]);
  });

  it("stops at the digit test when the kernel returned nothing (constructed)", () => {
    const { scene, context } = recorded("shortInteger")[0];
    const refused = { ...scene, shortInteger: { ...scene.shortInteger, value: "nil" } };
    expect(shortInteger.frames(refused, context).map((f) => f.op)).toEqual(["ldur", "and", "sub", "tst"]);
  });
});

describe("number walk", () => {
  it.each(recorded("numberWalk").map((r) => [r.step.index, r] as const))("step %i", (_, { scene, context }) => {
    const w = scene.numberWalk;
    expect(w.segments.map((s) => s.text).join("")).toBe(w.text);
    expect(segmentOf(w).every((owner) => owner >= 0)).toBe(true);
    expect(w.segments[w.segments.length - 1].magnitudeAfter).toBe(w.info.magnitude);
    const frames = numberWalk.frames(scene, context);
    expect(frames).toHaveLength(w.segments.length + 1);
    // The flags the segments set add up to the recorded ones.
    expect(walkedInfo(w, w.segments.length)).toEqual({ ...w.info, overflowed: false });
    expect(walkedInfo(w, 1).fraction).toBe(false);
    expect(walkedInfo(w, w.segments.length + 1)).toEqual(w.info);
    if (w.fromBuffer) expect(frames.flatMap((f) => f.marks)).toEqual([]);
  });
});

describe("integer conversion", () => {
  it.each(recorded("conversion").filter(({ scene }) => scene.conversion.tier === "int").map((r) => [r.step.index, r] as const))(
    "step %i",
    (_, { scene, context }) => {
      const frames = conversion.frames(scene, context);
      expect(frames).toHaveLength(2);
      expect(frames.flatMap((f) => f.marks)).toEqual([]);
      const { container } = render(<conversion.View scene={scene} frame={1} context={context} />);
      expect(container.querySelector(".wt-stored")?.textContent).toBe(`${scene.conversion.member}=${scene.conversion.stored}`);
    }
  );
});

describe("Eisel-Lemire", () => {
  it("has a frame per step of the kernel and touches no input", () => {
    const { scene, context, e } = eisel();
    const frames = conversion.frames(scene, context);
    expect(e.secondMultiply).toBe(false);
    expect(eiselTimeline(e).names).toEqual([
      "magnitude", "clz", "lsl", "table", "multiply", "test", "shift", "round", "power", "fields"
    ]);
    expect(frames).toHaveLength(10);
    expect(frames.flatMap((f) => f.marks)).toEqual([]);
  });

  // The strips are coloured and slid by these relations, so they have to hold of the recording.
  it("moves bits the way the strips draw it", () => {
    const { e, scene } = eisel();
    const high = parseWord(e.productHigh);
    expect(parseWord(e.magnitude) << BigInt(e.leadingZeros)).toBe(parseWord(e.normalized));
    expect(bitsOf(parseWord(e.normalized))[0]).toBe(1);
    expect(Number(high >> 63n)).toBe(e.upperBit);
    expect(high >> BigInt(e.shift)).toBe(parseWord(e.mantissaWide));
    expect((parseWord(e.mantissaWide) + BigInt(e.roundBit)) >> 1n).toBe(parseWord(e.mantissaRounded));
    expect(bitsOf(parseWord(e.mantissaWide))[tones(wideTone).indexOf("one")]).toBe(1);
    expect(bitsOf(parseWord(e.mantissaRounded))[roundedTones(e).indexOf("one")]).toBe(1);
    expect((high & parseWord(e.precisionMask)) === parseWord(e.precisionMask)).toBe(e.secondMultiply);
    expect(exactDeclined(scene.conversion.info)).toBe("magnitude");
  });

  it("assembles the recorded sign, exponent and mantissa", () => {
    const { e, scene } = eisel();
    expect(doubleFields(e.bits)).toEqual({ sign: e.sign, biasedExponent: e.biasedExponent, mantissa: parseWord(e.mantissa) });
    expect(scene.conversion.storedBits).toBe(e.bits);
    expect(scene.conversion.stored).toBe(e.value);
  });

  it("names every bit of a strip", () => {
    const { e } = eisel();
    expect(count(magnitudeTones(e, true), "lead")).toBe(e.leadingZeros);
    expect(count(magnitudeTones(e, false), "lead")).toBe(0);
    expect(count(productTones(e, "product"), "sig")).toBe(64);
    expect(count(productTones(e, "tested"), "test")).toBe(testedBits(e));
    const kept = productTones(e, "kept");
    expect([count(kept, "one"), count(kept, "mantissa"), count(kept, "round")]).toEqual([1, 52, 1]);
    expect(kept.indexOf("one")).toBe(1 - e.upperBit);
  });

  // Constructed by flipping fields of the recording; not a number the parser converted. It covers
  // the second multiply and the carry, which the recorded number does not take.
  it("adds a frame for the second multiply and draws the carry (constructed)", () => {
    const { scene, context, e } = eisel();
    const altered: EiselLemire = { ...e, secondMultiply: true, carried: true, roundBit: 1, mantissaRounded: "0x0020000000000000" };
    const built = { ...scene, conversion: { ...scene.conversion, eiselLemire: altered } };
    const frames = conversion.frames(built, context);
    expect(frames).toHaveLength(11);
    expect(frames[8].note).toContain("carried");
    expect(roundedTones(altered).indexOf("one")).toBe(10);
    frames.forEach((_, frame) => render(<conversion.View scene={built} frame={frame} context={context} />).unmount());
  });
});

// Constructed: no number in the recorded document takes Clinger's path. 2.5 is 25 / 10.
describe("exact conversion (constructed, not recorded)", () => {
  const c: Conversion = {
    member: "score",
    tier: "exact",
    info: { magnitude: "25", exponent: -1, digitCount: 2, negative: true, fraction: true, hasExponent: false, overflowed: false },
    stored: "-2.5",
    storedBits: "0xC004000000000000",
    exact: { significand: "-25", power: 1, scale: "10.0", divides: true }
  };
  const scene: SceneOf<"conversion"> = { kind: "conversion", verified: false, conversion: c };
  const context: SceneContext = { trace, step: trace.steps[0] };

  it("is one divide", () => {
    expect(conversion.frames(scene, context).map((f) => f.op)).toEqual(["ucvtf", "ldr", "fdiv", "str"]);
    const { container, rerender } = render(<conversion.View scene={scene} frame={0} context={context} />);
    expect(container.textContent).not.toContain("10.0");
    rerender(<conversion.View scene={scene} frame={3} context={context} />);
    expect(container.textContent).toContain("-25÷10.0");
    expect(container.textContent).toContain("sign 1exponent 1024");
    expect(container.textContent).toContain("score=-2.5");
  });

  it("multiplies for a positive power and does neither for none", () => {
    const of = (exact: Conversion["exact"]) =>
      conversion.frames({ ...scene, conversion: { ...c, exact } }, context).map((f) => f.op);
    expect(of({ significand: "25", power: 2, scale: "100.0", divides: false })).toContain("fmul");
    expect(of({ significand: "25", power: 0, scale: "1", divides: false })).toEqual(["ucvtf", "str"]);
  });
});
