import { describe, expect, it } from "vitest";
import { walkthrough as trace } from "../../test/fixtures";
import { demoValue } from "../../home/demo";
import { valueRows, valueText } from "../../walkthrough/lib/describe";
import { READ_RATE, beamPath, chunkOf, connections, firedLink, firstStop, freshSplit, links, nextBoundary, packetState, packets, pour, pourRate, slots, tones, valueParts } from "./pour";
import { carried, spelled, swell, wavePath } from "./wave";

const total = trace.bytes.length;
const all = slots(trace);
const changes = links(trace);

describe("slots", () => {
  it("has one for every character, covering every byte once", () => {
    expect(all.map((slot) => slot.char).join("")).toBe(trace.document);
    expect(all[0].start).toBe(0);
    all.forEach((slot, i) => expect(slot.end).toBe(all[i + 1]?.start ?? total));
  });
});

describe("packets", () => {
  const rows = packets(trace);

  it("has one for every chunk, covering that chunk's bytes once and in order", () => {
    expect(rows).toHaveLength(trace.chunks.length);
    trace.chunks.forEach(({ offset, length }, index) => {
      expect(rows[index][0].start).toBe(offset);
      rows[index].forEach((cell, i) => expect(cell.end).toBe(rows[index][i + 1]?.start ?? offset + length));
    });
  });

  it("spells the document where no character is cut", () => {
    for (const row of rows.filter((cells) => cells.every((cell) => !cell.cut))) {
      const text = row.map((cell) => cell.text).join("");
      expect(trace.document).toContain(text);
    }
    expect(rows[0].map((cell) => cell.text).join("")).toBe(trace.document.slice(0, rows[0].length));
  });

  it("shows a character a chunk cut as the bytes each chunk carries", () => {
    const cut = rows.flat().filter((cell) => cell.cut);
    expect(cut.map((cell) => cell.text)).toEqual(["F0 9F", "98 80"]);
    expect(cut[0].end).toBe(cut[1].start);
    expect(chunkOf(trace, cut[0].start) + 1).toBe(chunkOf(trace, cut[1].start));
  });
});

describe("links", () => {
  it("is the steps the recording marks as having changed the value", () => {
    const marked = trace.steps.filter((step) => step.length > 0 && step.value.some((member) => member.changed)).map((step) => step.index);
    expect(changes.map((link) => link.step)).toEqual(marked);
  });

  it("gives what each member read before and after, and replays to the finished value", () => {
    const value = new Map<string, string>();
    for (const link of changes) {
      expect(link.end).toBeGreaterThan(link.offset);
      expect(chunkOf(trace, link.offset)).toBe(link.chunk);
      expect(chunkOf(trace, link.end - 1)).toBe(link.chunk);
      for (const change of link.changes) {
        expect(change.before).toBe(value.get(change.path));
        value.set(change.path, change.after);
      }
    }
    for (const member of demoValue(trace, total)) expect(value.get(member.path)).toBe(member.text);
  });

  it("takes in the content steps a string's change accounts for", () => {
    const decoder = new TextDecoder();
    const spelled = (link: (typeof changes)[number]) => decoder.decode(new Uint8Array(trace.bytes.slice(link.offset, link.end)));
    const link = changes.find((each) => each.changes[0].after.endsWith('"au lait" ') && !each.changes[0].before!.includes("au lait"))!;
    expect(spelled(link)).toBe('\\"au lait\\" ');
    // A change that is one step's work covers that step and no more.
    for (const each of changes) {
      const step = trace.steps[each.step];
      expect(each.end).toBe(step.offset + step.length);
      expect(each.offset).toBeLessThanOrEqual(step.offset);
      if (step.kind === "number" || step.kind === "literal" || step.kind === "string") expect(each.offset).toBe(step.offset);
    }
    // No two overlap.
    changes.forEach((each, i) => expect(each.offset).toBeGreaterThanOrEqual(changes[i - 1]?.end ?? 0));
  });

  it("fires one once all its bytes are in", () => {
    const [first, second] = changes;
    expect(firedLink(changes, first.end - 1)).toBeNull();
    expect(firedLink(changes, first.end)).toBe(first);
    expect(firedLink(changes, second.end - 1)).toBe(first);
    expect(firedLink(changes, total)).toBe(changes.at(-1));
  });

  it("stops the reading at the first change it passes", () => {
    const [first, second] = changes;
    expect(firstStop(changes, 0, first.end - 1)).toBeNull();
    expect(firstStop(changes, first.end - 1, first.end + 0.5)).toBe(first.end);
    expect(firstStop(changes, first.end, second.end - 1)).toBeNull();
    expect(firstStop(changes, 0, total)).toBe(first.end);
  });
});

describe("connections", () => {
  it("connects each chunk only to the fields it has updated so far", () => {
    expect(connections(changes, null)).toEqual([]);
    for (const change of changes) {
      const expected = new Set<string>();
      for (const step of trace.steps.slice(0, change.step + 1)) {
        for (const member of step.value) {
          if (step.length && member.changed) expected.add(`${step.chunk}:${member.path}`);
        }
      }
      expect(connections(changes, change).map(({ chunk, path }) => `${chunk}:${path}`)).toEqual([...expected]);
    }
  });
});

describe("freshSplit and valueParts", () => {
  it("splits a value where the change began", () => {
    expect(freshSplit(undefined, "4821")).toEqual({ held: "", fresh: "4821" });
    expect(freshSplit("Caf", "Café")).toEqual({ held: "Caf", fresh: "é" });
    expect(freshSplit("", "Caf")).toEqual({ held: "", fresh: "Caf" });
  });

  it("prints every member as the walkthrough does, at every change", () => {
    for (const link of changes) {
      for (const row of valueRows(trace.model.members, demoValue(trace, link.end))) {
        const parts = valueParts(row, link.changes.find((change) => change.path === row.path));
        expect(parts ? parts.held + parts.fresh + parts.tail : undefined).toBe(valueText(row));
      }
    }
  });

  it("marks what the change added, and a string's opening quote with its first change", () => {
    const text = { kind: "StreamString", text: "Café", streaming: true };
    expect(valueParts(text, { path: "text", before: "Caf", after: "Café" })).toEqual({ held: '"Caf', fresh: "é", tail: "" });
    expect(valueParts({ ...text, text: "" }, { path: "text", after: "" })).toEqual({ held: "", fresh: '"', tail: "" });
    expect(valueParts({ ...text, streaming: false })).toEqual({ held: '"Café', fresh: "", tail: '"' });
    // A change that is no longer the member's text marks nothing.
    expect(valueParts(text, { path: "text", before: "", after: "Caf" })).toEqual({ held: '"Café', fresh: "", tail: "" });
    expect(valueParts({ kind: "Int", streaming: false })).toBeNull();
  });
});

describe("tones", () => {
  it("has one for every byte, by the step that consumed it", () => {
    const all = tones(trace);
    expect(all).toHaveLength(total);
    for (const step of trace.steps) {
      const tone = all[step.offset];
      if (step.length === 0) continue;
      if (step.kind === "number") expect(tone).toBe("num");
      if (step.kind === "key") expect(tone).toBe("key");
      if (step.kind === "run" || step.kind === "escape") expect(tone).toBe("str");
      if (step.kind === "open" || step.kind === "separator") expect(tone).toBe("mark");
    }
  });
});

describe("packetState", () => {
  it("goes from not sent, through coming in and being read, to read", () => {
    const { index, offset, length } = trace.chunks[2];
    expect(packetState(trace, index, offset, null)).toBe("await");
    expect(packetState(trace, index, offset, index)).toBe("now");
    expect(packetState(trace, index, offset + 1, null)).toBe("now");
    expect(packetState(trace, index, offset + length, null)).toBe("in");
    expect(packetState(trace, index + 1, offset + length, null)).toBe("await");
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

  it("reads one chunk at reading speed, and a longer jump in a second and a half", () => {
    for (const { offset, length } of trace.chunks) expect(pourRate(offset, offset + length)).toBe(READ_RATE);
    expect(total / pourRate(0, total)).toBeCloseTo(1.5);
  });
});

describe("beamPath", () => {
  it("leaves and arrives level beside the stream, and upright below it", () => {
    expect(beamPath({ x: 0, y: 10 }, { x: 100, y: 50 })).toBe("M0.0 10.0C50.0 10.0 50.0 50.0 100.0 50.0");
    expect(beamPath({ x: 20, y: 10 }, { x: 40, y: 210 }, true)).toBe("M20.0 10.0C20.0 110.0 40.0 110.0 40.0 210.0");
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
