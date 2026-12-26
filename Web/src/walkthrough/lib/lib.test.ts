import { describe, expect, it } from "vitest";
import { walkthrough as trace } from "../../test/fixtures";
import { carried } from "../scenes/carry";
import { framesOf } from "../scenes/index";
import { skipHops } from "../scenes/skip";
import { callLog, callText, panelState, splitCalls, stepTitle, valueRows, valueText } from "./describe";
import { firstHit, phaseOf, utf8Glyphs, wordHex } from "./format";
import { mark, tapeKindAt } from "./scene";
import { arrivedEnd, byteStates, tapeFocus } from "./tape";
import { beats, chunkSegments, locate, locateStart, nextStep, previousStep, startFrom, stepAtOffset } from "./timeline";

const count = (scene: Parameters<typeof framesOf>[0], step: (typeof trace.steps)[number]) =>
  framesOf(scene, { trace, step }).length;
const overview = beats(trace, count, false);
const detail = beats(trace, count, true);

describe("format", () => {
  it("draws a multi-byte character on its lead byte and dots on the rest", () => {
    const bytes = Array.from(new TextEncoder().encode("é 😀"));
    expect(utf8Glyphs(bytes)).toEqual(["é", "·", "␣", "😀", "·", "·", "·"]);
  });

  it("keeps one glyph per byte when a sequence is cut short", () => {
    expect(utf8Glyphs([0x41, 0xf0, 0x9f])).toEqual(["A", "·", "·"]);
    expect(utf8Glyphs(trace.bytes)).toHaveLength(trace.bytes.length);
  });

  it("writes a little-endian load as its word", () => {
    expect(wordHex([0x74, 0x72, 0x75, 0x65])).toBe("65757274");
  });

  it("finds the first set lane across the two halves", () => {
    const mask = (lane: number) => Array.from({ length: 16 }, (_, i) => i === lane || i === 15);
    expect(firstHit(mask(3)).lane).toBe(3);
    expect(firstHit(mask(11)).lane).toBe(11);
    expect(firstHit(mask(11)).lowEmpty).toBe(1);
    expect(firstHit(Array(16).fill(false)).lane).toBe(16);
  });

  it("gives a row its phase", () => {
    expect([phaseOf(0, 1), phaseOf(1, 1), phaseOf(2, 1)]).toEqual(["past", "now", "future"]);
  });
});

describe("scene marks", () => {
  it("follows a resolved range within a load, then falls back to the load or step", () => {
    const step = trace.steps.find((s) => s.kind === "number")!;
    const window = { from: 1, to: 13, kind: "window" } as const;
    const cursor = { from: 3, to: 6, kind: "cursor" } as const;
    expect(tapeFocus(step, [window, cursor])).toBe(4.5);
    expect(tapeFocus(step, [window])).toBe(7);
    expect(tapeFocus(step, [])).toBe(step.offset + step.length / 2);
    expect(tapeFocus(trace.steps[0], [window])).toBe(0);
  });

  const scene = trace.steps.flatMap((s) => s.scenes).find((s) => s.origin !== undefined && s.origin > 0)!;

  it("are placed at the scene's origin", () => {
    expect(mark(scene, 2, 5, "window")).toEqual([{ from: scene.origin! + 2, to: scene.origin! + 5, kind: "window" }]);
  });

  it("are nothing for an empty range or a scene with no place in the document", () => {
    expect(mark(scene, 4, 4, "cursor")).toEqual([]);
    expect(mark({ ...scene, origin: undefined }, 0, 4, "cursor")).toEqual([]);
  });

  it("let the last mark covering a byte win", () => {
    const marks = [...mark(scene, 0, 8, "window"), ...mark(scene, 3, 4, "cursor")];
    expect(tapeKindAt(scene.origin! + 3, marks)).toBe("cursor");
    expect(tapeKindAt(scene.origin! + 4, marks)).toBe("window");
    expect(tapeKindAt(scene.origin! + 8, marks)).toBeUndefined();
  });
});

describe("timeline", () => {
  it("has one beat per scene in the overview, drawn finished", () => {
    const sceneCount = trace.steps.reduce((n, step) => n + Math.max(step.scenes.length, 1), 0);
    expect(overview).toHaveLength(sceneCount);
    for (const beat of overview) expect(beat.frame).toBe(beat.frames - 1);
  });

  it("has one beat per frame when stepped in, in order", () => {
    expect(detail.length).toBeGreaterThan(overview.length);
    const first = detail.find((b) => b.frames > 1)!;
    const run = detail.filter((b) => b.step === first.step && b.scene === first.scene);
    expect(run.map((b) => b.frame)).toEqual(Array.from({ length: first.frames }, (_, i) => i));
  });

  it("keeps the scene when switching lists", () => {
    const at = overview[40];
    const there = detail[locate(detail, at)];
    expect([there.step, there.scene, there.frame]).toEqual([at.step, at.scene, 0]);
    expect(locate(overview, there)).toBe(40);
  });

  it("moves by whole steps", () => {
    const multi = overview.findIndex((b, i) => overview[i + 1]?.step === b.step);
    expect(overview[nextStep(overview, multi)].step).toBe(overview[multi].step + 1);
    expect(previousStep(overview, multi + 1)).toBe(multi);
    expect(overview[previousStep(overview, multi)].step).toBe(overview[multi].step - 1);
    expect(nextStep(overview, overview.length - 1)).toBe(overview.length - 1);
    expect(previousStep(overview, 0)).toBe(0);
  });

  it("splits the scrubber into the parse calls and the closing finish", () => {
    const segments = chunkSegments(trace, overview);
    expect(segments.map((s) => s.chunk)).toEqual([...trace.chunks.map((c) => c.index), trace.chunks.length]);
    expect(segments[0].from).toBe(0);
    expect(segments[segments.length - 1].to).toBe(overview.length);
    for (let i = 1; i < segments.length; i++) expect(segments[i].from).toBe(segments[i - 1].to);
  });

  it("finds a step for every byte of the document", () => {
    for (let offset = 0; offset < trace.bytes.length; offset++) {
      const step = stepAtOffset(trace, offset);
      expect(step, `byte ${offset}`).toBeDefined();
      const { offset: from, length } = trace.steps[step!];
      expect(offset >= from && offset < from + length).toBe(true);
    }
  });

  it("reads a place out of a link", () => {
    expect(startFrom("")).toBeNull();
    expect(startFrom("?step=x")).toBeNull();
    expect(startFrom("?step=38")).toEqual({ step: 38, scene: 0, frame: undefined });
    const start = startFrom("?step=38&scene=0&frame=2")!;
    const beat = detail[locateStart(detail, start)];
    expect([beat.step, beat.scene, beat.frame]).toEqual([38, 0, 2]);
    expect(overview[locateStart(overview, { step: 4, scene: 1 })].scene).toBe(1);
  });
});

describe("tape", () => {
  it("shows only the first chunk as arrived on the first step", () => {
    const states = byteStates(trace, trace.steps[0]);
    const first = trace.chunks[0];
    expect(states.filter((s) => s !== "pending")).toHaveLength(first.length);
    expect(states.slice(0, first.length).every((s) => s === "arriving")).toBe(true);
  });

  it("marks exactly the step's bytes as now, with consumed bytes behind and arrived ones ahead", () => {
    for (const step of trace.steps) {
      const states = byteStates(trace, step);
      const end = arrivedEnd(trace, step);
      states.forEach((state, offset) => {
        if (offset >= end) expect(state).toBe("pending");
        else if (offset >= step.offset && offset < step.offset + step.length) expect(state).toBe("now");
        else if (offset < step.offset) expect(state).toBe("done");
        else expect(["ahead", "arriving"]).toContain(state);
      });
    }
  });

  it("has every byte arrived by finish()", () => {
    const last = trace.steps[trace.steps.length - 1];
    expect(last.kind).toBe("finish");
    expect(byteStates(trace, last).every((s) => s === "done")).toBe(true);
  });
});

describe("describe", () => {
  it("titles every step", () => {
    for (const step of trace.steps) expect(stepTitle(step, trace.chunks.length)).not.toBe("");
  });

  it("tells the calls in a title from its words, and loses none of it", () => {
    expect(splitCalls("parse() call 1 of 9")).toEqual(["parse()", " call 1 of 9"]);
    expect(splitCalls("finish()")).toEqual(["finish()"]);
    for (const step of trace.steps) {
      const title = stepTitle(step, trace.chunks.length);
      expect(splitCalls(title).join("")).toBe(title);
    }
  });

  it("writes a call as it would be written", () => {
    expect(callText({ method: "key", text: "id" })).toBe('key("id")');
    expect(callText({ method: "endObject" })).toBe("endObject()");
  });

  it("lists the model's members with what has been written so far", () => {
    const opened = trace.steps.find((s) => s.calls.some((c) => c.method === "stringBegin"))!;
    const rows = valueRows(trace.model.members, opened.value);
    expect(rows.map((r) => r.path)).toEqual(trace.model.members.map((m) => m.path));
    const text = rows.find((r) => r.path === "text")!;
    expect(text.streaming).toBe(true);
    // An open string has no closing quote yet.
    expect(valueText(text)).toBe('"');
    expect(valueText(rows.find((r) => r.path === "score")!)).toBeUndefined();
    expect(rows.find((r) => r.path === "usage")!.container).toBe(true);
  });

  it("holds the step before's value until the step's last beat", () => {
    const step = trace.steps.find((s) => s.kind === "number" && !s.cut)!;
    const before = panelState(trace, step, false);
    const after = panelState(trace, step, true);
    expect(before.state).toBe(step.stateBefore);
    expect(before.made).toBe(false);
    expect(before.value.find((v) => v.path === "id")!.text).toBeUndefined();
    expect(before.value.some((v) => v.changed)).toBe(false);
    expect(after.value.find((v) => v.path === "id")).toMatchObject({ text: "4821", changed: true });
    expect(after.was).toBe(step.stateBefore);
    expect(panelState(trace, trace.steps[0], false)).toMatchObject({ depth: 0, containers: [], frames: [] });
  });

  it("ends on the value the recording printed", () => {
    const rows = valueRows(trace.model.members, trace.steps[trace.steps.length - 1].value);
    for (const row of rows.filter((r) => !r.container)) expect(trace.result).toContain(row.text!);
  });
});

describe("callLog", () => {
  const calls = trace.steps.flatMap((step) => step.calls.map((call) => ({ step: step.index, call })));
  const steps = calls.map((each) => each.step);

  it("lists the newest first and marks the step's own", () => {
    const step = trace.steps[steps[5]];
    const log = callLog(trace, step, true, 4);
    expect(log.map((each) => each.step)).toEqual(steps.slice(2, 6).reverse());
    expect(log.map((each) => each.now)).toEqual([true, false, false, false]);
    // Until the step has made its call, the log is the one the step before left.
    expect(callLog(trace, step, false, 4).map((each) => each.step)).toEqual(steps.slice(1, 5).reverse());
  });

  it("stays as it was on a step that calls nothing, and is empty before the first call", () => {
    const quiet = trace.steps.find((step) => step.calls.length === 0 && step.index > steps[4])!;
    const log = callLog(trace, quiet, true, 4);
    expect(log).toHaveLength(4);
    expect(log.some((each) => each.now)).toBe(false);
    expect(callLog(trace, trace.steps[0], true, 4)).toEqual([]);
    expect(callLog(trace, trace.steps[trace.steps.length - 1], true, 1000)).toHaveLength(calls.length);
  });
});

describe("chunk boundaries", () => {
  const carries = trace.steps.flatMap((s) => s.scenes).flatMap((s) => (s.kind === "carry" ? [s.carry] : []));

  it("one per parse call, each saying what is held", () => {
    expect(carries).toHaveLength(trace.chunks.length);
    expect(carried(carries[0])).toMatch(/new parser/);
    for (const carry of carries) expect(carried(carry)).not.toBe("");
  });

  it("names the held bytes when a character or a token was cut", () => {
    const utf8 = carries.find((c) => c.fields.pendingUTF8.length > 0)!;
    expect(carried(utf8)).toContain(`${utf8.fields.pendingUTF8.length} bytes into a character`);
    expect(carried(carries.find((c) => c.fields.buffer.length > 0 && c.fields.isKeyToken)!)).toMatch(/inside a key/);
    expect(carried(carries.find((c) => c.fields.buffer.length > 0 && !c.fields.isKeyToken)!)).toMatch(/inside a number/);
  });
});

describe("skip hops", () => {
  const skip = trace.steps.flatMap((s) => s.scenes).flatMap((s) => (s.kind === "skip" ? [s.skip] : []))[0];
  const hops = skipHops(skip);

  it("cover the skipped bytes end to end with no gap", () => {
    expect(hops[0].from).toBe(skip.from);
    expect(hops[hops.length - 1].to).toBe(skip.end);
    for (let i = 1; i < hops.length; i++) expect(hops[i].from).toBe(hops[i - 1].to);
  });

  it("draw a literal as one hop and report one sink call", () => {
    expect(hops.filter((h) => h.action === "literal")).toHaveLength(1);
    expect(hops.filter((h) => h.emits)).toHaveLength(1);
    expect(hops[hops.length - 1].depthAfter).toBe(skip.startDepth - 1);
  });
});
