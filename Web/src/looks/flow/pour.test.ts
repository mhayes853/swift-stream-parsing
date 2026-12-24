import { describe, expect, it } from "vitest";
import { walkthrough as trace } from "../../test/fixtures";
import { FLIGHT_MS, chunkFill, chunkOf, cutBytes, landedBy, launch, nextBoundary, pour, pourRate, slotState, slots, trimLog } from "./pour";
import { carried, spelled, swell, wavePath } from "./wave";

const total = trace.bytes.length;
const all = slots(trace);

describe("slots", () => {
  it("has one for every character, covering every byte once", () => {
    expect(all.map((slot) => slot.char).join("")).toBe(trace.document);
    expect(all[0].start).toBe(0);
    all.forEach((slot, i) => expect(slot.end).toBe(all[i + 1]?.start ?? total));
  });

  it("marks one character for each chunk after the first as where it opens", () => {
    expect(all.filter((slot) => slot.opens)).toHaveLength(trace.chunks.length - 1);
    for (const { index, offset } of trace.chunks.slice(1)) {
      const slot = all.find((each) => each.opens && each.chunk === index)!;
      expect(slot.start).toBeLessThanOrEqual(offset);
      expect(slot.end).toBeGreaterThan(offset);
    }
  });
});

describe("slotState", () => {
  it("goes from empty, through the air, to in", () => {
    const slot = all[5];
    expect(slotState(slot, 5, 5)).toBe("await");
    expect(slotState(slot, 6, 2)).toBe("fly");
    expect(slotState(slot, 9, 6)).toBe("in");
  });

  it("shows the bytes it has of a character a chunk cut", () => {
    const boundary = trace.chunks.map(({ offset }) => offset).find((offset) => all.some((s) => s.start < offset && offset < s.end))!;
    expect(boundary).toBeGreaterThan(0);
    const slot = all.find((s) => s.start < boundary && boundary < s.end)!;
    expect(slotState(slot, boundary, boundary)).toBe("cut");
    expect(cutBytes(trace, slot, boundary)).toEqual(["F0", "9F"]);
    expect(slotState(slot, slot.end, boundary)).toBe("fly");
  });
});

describe("nextBoundary", () => {
  it("is one chunk on from a boundary, and the chunk's own end from inside it", () => {
    let at = 0;
    for (const { offset, length } of trace.chunks) {
      if (length > 1) expect(nextBoundary(trace, offset + 0.5)).toBe(offset + length);
      at = nextBoundary(trace, at);
      expect(at).toBe(offset + length);
    }
    expect(nextBoundary(trace, total)).toBe(total);
  });
});

describe("pour", () => {
  it("runs at the rate and stops at the target", () => {
    expect(pour(10, 40, 100, 100)).toBeCloseTo(20);
    expect(pour(10, 40, 5000, 100)).toBe(40);
    expect(pour(10, 40, 0, 100)).toBe(10);
  });

  it("takes about a second at most, however far it goes", () => {
    expect(total / pourRate(0, total)).toBeLessThanOrEqual(1);
    expect(pourRate(0, 3)).toBe(pourRate(20, 30));
  });
});

describe("landedBy", () => {
  const log = [
    { time: Number.NEGATIVE_INFINITY, bytes: 4 },
    { time: 100, bytes: 10 },
    { time: 200, bytes: 20 }
  ];

  it("is what had been sent a flight ago", () => {
    expect(landedBy(log, 100)).toBe(4);
    expect(landedBy(log, 100 + FLIGHT_MS)).toBe(10);
    expect(landedBy(log, 199 + FLIGHT_MS)).toBe(10);
    expect(landedBy(log, 1e6)).toBe(20);
  });

  it("answers the same after the log is trimmed", () => {
    for (const now of [0, 150 + FLIGHT_MS, 1e6]) expect(landedBy(trimLog(log, now), now)).toBe(landedBy(log, now));
    expect(trimLog(log, 1e6)).toEqual([log[2]]);
  });
});

describe("launch", () => {
  it("starts every character upstream of its slot, some above and some below", () => {
    const from = all.map((_, i) => launch(i));
    for (const { dx } of from) expect(dx).toBeLessThan(0);
    expect(from.some(({ dy }) => dy > 0) && from.some(({ dy }) => dy < 0)).toBe(true);
    expect(launch(7)).toEqual(launch(7));
  });
});

describe("chunkFill", () => {
  it("fills each chunk in turn", () => {
    const { offset, length, index } = trace.chunks[2];
    expect(chunkFill(trace, index, offset)).toBe(0);
    expect(chunkFill(trace, index, offset + length / 2)).toBeCloseTo(0.5);
    expect(chunkFill(trace, index, total)).toBe(1);
    expect(chunkOf(trace, offset)).toBe(index);
  });
});

describe("the divider's wave", () => {
  it("spans the width and swells with the scroll, up to a limit", () => {
    const path = wavePath(1200, 60, 10, 3, 0);
    expect(path.startsWith("M0.0 60.0")).toBe(true);
    expect(path.endsWith("1200.0 60.0")).toBe(true);
    expect(path).not.toContain("NaN");
    expect(swell(-900)).toBe(swell(900));
    expect(swell(900)).toBeGreaterThan(swell(0));
    expect(swell(1e6)).toBe(swell(1e5));
  });

  it("carries the name from the bottom of the window to the top", () => {
    expect(carried(900, 900)).toBe(0);
    expect(carried(450, 900)).toBe(0.5);
    expect(carried(-50, 900)).toBe(1);
    expect(spelled("Install")).toBe("49 6E 73 74 61 6C 6C");
  });
});
