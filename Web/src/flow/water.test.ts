import { readFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { stillWater } from "./course";
import { LANES, channels, lineStyles, quickOf } from "./water";

const tokens = readFileSync(join(__dirname, "tokens.css"), "utf8");

describe("the river's colours", () => {
  it("are read as three channels", () => {
    expect(channels("#ff8000")).toEqual([1, 128 / 255, 0]);
  });

  it("are written as #rrggbb in both schemes, which is all the shader's side can read", () => {
    for (const name of ["glint", "warm", "quick"]) {
      const values = [...tokens.matchAll(new RegExp(`--flow-${name}: ([^;]+);`, "g"))].map(([, value]) => value);
      expect(values).toHaveLength(2);
      for (const value of values) expect(value).toMatch(/^#[0-9a-f]{6}$/);
    }
  });
});

describe("the lines", () => {
  it("are brightest one in eight, and in the middle", () => {
    const bright = lineStyles.filter(({ width }) => width > 1);
    expect(bright).toHaveLength(Math.ceil(LANES.length / 8));
    expect(bright[3].alpha).toBeGreaterThan(bright[0].alpha);
  });

  it("carry something quick that comes round again, and is longer in a stronger current", () => {
    const calm = { ...stillWater(1400, 860), current: 0, travelled: -5000 };
    for (const lane of [0, 7, 50]) {
      const { length, period, along } = quickOf(lane, calm);
      expect(along).toBeGreaterThanOrEqual(0);
      expect(along).toBeLessThan(period);
      expect(length).toBeLessThan(period);
      expect(quickOf(lane, { ...calm, current: 500 }).length).toBeCloseTo(length + 70);
    }
  });
});
