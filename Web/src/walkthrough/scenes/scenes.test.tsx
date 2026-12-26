import { render } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { walkthrough as trace } from "../../test/fixtures";
import { arrivedEnd } from "../lib/tape";
import type { SceneKind } from "../types";
import { framesOf, moduleFor, scenes } from "./index";

// Every scene in the committed recording, held to what the shell assumes of one. These run over
// the real trace, so a regenerated bundle that a scene cannot draw fails here.

const all = trace.steps.flatMap((step) => step.scenes.map((scene, index) => ({ step, scene, index })));

describe("every recorded scene", () => {
  it("is of a kind the registry draws", () => {
    const kinds = new Set(all.map(({ scene }) => scene.kind));
    for (const kind of kinds) expect(scenes[kind as SceneKind], kind).toBeDefined();
  });

  it("was verified against the shipped parser", () => {
    expect(trace.verified).toEqual({ events: true, states: true, content: true, scenes: true, value: true });
    for (const { scene } of all) expect(scene.verified).toBe(true);
  });

  it.each(all.map((entry) => [`step ${entry.step.index} ${entry.scene.kind}`, entry] as const))(
    "%s names every frame and marks only bytes that have arrived",
    (_, { step, scene }) => {
      const frames = framesOf(scene, { trace, step });
      expect(frames.length).toBeGreaterThan(0);
      const end = arrivedEnd(trace, step);
      for (const frame of frames) {
        expect(frame.op).not.toBe("");
        expect(frame.note).not.toBe("");
        for (const mark of frame.marks) {
          expect(mark.from).toBeGreaterThanOrEqual(0);
          expect(mark.to).toBeGreaterThan(mark.from);
          // `next` may sit one past the chunk: "resume here" when the chunk ended.
          expect(mark.to).toBeLessThanOrEqual(mark.kind === "next" ? end + 1 : end);
        }
      }
    }
  );

  it.each(all.map((entry) => [`step ${entry.step.index} ${entry.scene.kind}`, entry] as const))(
    "%s draws at every frame",
    (_, { step, scene }) => {
      const context = { trace, step };
      const { View, title } = moduleFor(scene);
      expect(title(scene)).not.toBe("");
      const count = framesOf(scene, context).length;
      for (let frame = 0; frame < count; frame++) {
        const { container, unmount } = render(<View scene={scene} frame={frame} context={context} />);
        expect(container.firstChild).not.toBeNull();
        unmount();
      }
    }
  );
});
