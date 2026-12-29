import { describe, expect, it } from "vitest";
import { followTo } from "./follow";

const window = (at: number) => ({ at, height: 400, content: 900 });

describe("followTo", () => {
  it("stays put while the row is in view", () => {
    expect(followTo(window(0), 100, 140)).toBe(0);
    expect(followTo(window(200), 300, 340)).toBe(200);
  });

  it("centres a row that is out of view, above or below", () => {
    expect(followTo(window(0), 480, 520)).toBe(300);
    expect(followTo(window(500), 280, 320)).toBe(100);
  });

  it("does not leave the drawing at either end", () => {
    expect(followTo(window(300), 20, 40)).toBe(0);
    expect(followTo(window(0), 860, 900)).toBe(500);
    expect(followTo({ at: 0, height: 400, content: 300 }, 280, 300)).toBe(0);
  });

  it("shows the top of what does not fit", () => {
    expect(followTo(window(0), 200, 700)).toBe(188);
  });
});
