import { render, screen } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { walkthrough as trace } from "../../test/fixtures";
import type { SceneContext } from "../lib/scene";
import type { SceneKind, SceneOf } from "../types";
import { escape } from "./escape";
import { stringRun } from "./stringRun";
import { focusLane, runPlan, splitByte } from "./strings";
import { utf8 } from "./utf8";

function recorded<K extends SceneKind>(kind: K): { scene: SceneOf<K>; context: SceneContext }[] {
  return trace.steps.flatMap((step) =>
    step.scenes
      .filter((scene): scene is SceneOf<K> => scene.kind === kind)
      .map((scene) => ({ scene, context: { trace, step } }))
  );
}

const at = <K extends SceneKind>(kind: K, step: number) => recorded(kind).find((r) => r.context.step.index === step)!;

describe("string run", () => {
  const runs = recorded("stringRun");

  it.each(runs.map((r) => [r.context.step.index, r] as const))("step %i ends on the recorded bytes", (_, { scene, context }) => {
    const run = scene.stringRun;
    const frames = stringRun.frames(scene, context);
    expect(frames).toHaveLength(run.blocks.length * 6 + (run.tail.length > 0 ? 1 : 0));
    expect(runPlan(run).last).toBe(frames.length - 1);
    const origin = scene.origin!;
    expect(frames[frames.length - 1].marks).toEqual([
      { from: origin + run.from, to: origin + run.end, kind: "cursor" },
      { from: origin + run.end, to: origin + run.end + 1, kind: "next" }
    ]);
  });

  it("takes one frame for a tail and six for a block", () => {
    const count = (step: number) => {
      const { scene, context } = at("stringRun", step);
      return stringRun.frames(scene, context).length;
    };
    expect(count(2)).toBe(1);
    expect(count(9)).toBe(6);
    expect(count(31)).toBe(7);
    expect(count(29)).toBe(13);
  });

  it("names the first set lane", () => {
    const { scene, context } = at("stringRun", 12);
    expect(stringRun.frames(scene, context)[5].note).toContain("Lane 7 ");
  });

  // Constructed, not recorded: no run in the recording ends on its first byte.
  it("loads nothing when the first byte ends the run", () => {
    const { scene, context } = at("stringRun", 2);
    const run = scene.stringRun;
    const peeled: SceneOf<"stringRun"> = {
      ...scene,
      stringRun: { ...run, from: run.end, peeled: true, blocks: [], tail: [] }
    };
    const frames = stringRun.frames(peeled, context);
    expect(frames).toHaveLength(1);
    expect(frames[0].marks).toEqual([{ from: scene.origin! + run.end, to: scene.origin! + run.end + 1, kind: "next" }]);
    render(<stringRun.View scene={peeled} frame={0} context={context} />);
    expect(screen.getByText("0 bytes")).toBeInTheDocument();
  });

  // Constructed, not recorded: a chunk that ends exactly where its second block does.
  it("ends on the last block when the chunk leaves no tail", () => {
    const { scene, context } = at("stringRun", 29);
    const run = scene.stringRun;
    const even: SceneOf<"stringRun"> = { ...scene, stringRun: { ...run, to: 34, end: 34, tail: [] } };
    const frames = stringRun.frames(even, context);
    expect(frames).toHaveLength(12);
    expect(frames[11].marks[0]).toEqual({ from: scene.origin! + run.from, to: scene.origin! + 34, kind: "cursor" });
  });
});

describe("UTF-8 validation", () => {
  it.each([25, 29])("step %i has a frame per operation and ends on the checked bytes", (step) => {
    const { scene, context } = at("utf8", step);
    const frames = utf8.frames(scene, context);
    expect(frames.map((f) => f.op)).toEqual(["ldr", "ext", "tbl", "tbl", "tbl", "and", "uqsub", "eor"]);
    const from = scene.origin! + scene.utf8.from;
    expect(frames[7].marks).toEqual([{ from, to: from + scene.utf8.length, kind: "cursor" }]);
  });

  it("says which bytes a cut character kept back", () => {
    const { scene, context } = at("utf8", 25);
    expect(utf8.frames(scene, context)[0].note).toContain("first 2 bytes are held back");
    // The parser's own field after that chunk is the same two bytes.
    expect(trace.chunks[context.step.chunk].after.pendingUTF8).toHaveLength(2);
  });

  it("works through a lane where a class survives", () => {
    const { scene, context } = at("utf8", 29);
    const lane = scene.utf8.lanes[focusLane(scene.utf8)];
    expect(lane.special).not.toBe(0);
    expect(lane.special).toBe(lane.values.reduce((a, b) => a & b));
    expect(utf8.frames(scene, context)[5].note).toContain('"two continuations"');
  });
});

describe("escape", () => {
  it.each([[20, 4], [22, 2], [24, 2]])("step %i takes %i frames and resumes after the escape", (step, count) => {
    const { scene, context } = at("escape", step);
    const frames = escape.frames(scene, context);
    expect(frames).toHaveLength(count);
    const end = scene.origin! + scene.escape.source.length;
    expect(end).toBe(context.step.offset + context.step.length);
    expect(frames[count - 1].marks).toEqual([
      { from: scene.origin, to: end, kind: "cursor" },
      { from: end, to: end + 1, kind: "next" }
    ]);
  });

  it("finds the chunk boundary inside the cut escape", () => {
    const { scene, context } = at("escape", 20);
    expect(escape.frames(scene, context)[0].note).toContain("after 4 bytes");
    const { container } = render(<escape.View scene={scene} frame={3} context={context} />);
    expect(container.querySelectorAll(".cut")).toHaveLength(1);
  });

  it("splits an encoded byte into its marker and the scalar's bits", () => {
    for (const { scene } of recorded("escape")) {
      const { decoded, scalar } = scene.escape;
      if (scalar === undefined) continue;
      const bits = decoded.map((byte) => splitByte(byte).payload).join("");
      expect(parseInt(bits, 2)).toBe(parseInt(scalar.slice(2), 16));
    }
  });

  // Constructed, not recorded: the document has no surrogate pair. U+1F600, written as two quads.
  const constructedPair: SceneOf<"escape"> = {
    kind: "escape",
    verified: false,
    escape: {
      form: "surrogatePair",
      source: Array.from("\\ud83d\\ude00", (c) => c.charCodeAt(0)),
      selector: 0x75,
      quads: [
        { digits: [0x64, 0x38, 0x33, 0x64], nibbles: [13, 8, 3, 13], value: 0xd83d, role: "high surrogate" },
        { digits: [0x64, 0x65, 0x30, 0x30], nibbles: [13, 14, 0, 0], value: 0xde00, role: "low surrogate" }
      ],
      scalar: "U+1F600",
      decoded: [0xf0, 0x9f, 0x98, 0x80],
      decodedText: "😀",
      fused: true
    }
  };

  it("joins a constructed surrogate pair", () => {
    const context = { trace, step: trace.steps[22] };
    const frames = escape.frames(constructedPair, context);
    expect(frames).toHaveLength(5);
    // No origin, so nothing in the document is marked.
    expect(frames.flatMap((f) => f.marks)).toEqual([]);
    const { rerender } = render(<escape.View scene={constructedPair} frame={2} context={context} />);
    expect(screen.queryByText("U+1F600")).toBeNull();
    rerender(<escape.View scene={constructedPair} frame={4} context={context} />);
    expect(screen.getByText("U+1F600")).toBeInTheDocument();
    expect(screen.getByText("0000111101")).toBeInTheDocument();
    expect(screen.getByText("1000000000")).toBeInTheDocument();
    expect(screen.getByText("😀")).toBeInTheDocument();
  });
});
