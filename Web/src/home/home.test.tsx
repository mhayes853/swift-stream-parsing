import { act, fireEvent, render, screen, within } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";
import benchmarks from "../../content/benchmarks.json";
import { type Benchmarks, formatValue, headlines } from "../lib/throughput";
import { media } from "../test/setup";
import { walkthrough as trace } from "../test/fixtures";
import { valueRows, valueText } from "../walkthrough/lib/describe";
import { DEMO_TIMING, demoDuration, demoEnd, demoFrame, demoValue, splitDocument } from "./demo";
import { Hero } from "./Hero";
import { DEPENDENCY, Install } from "./Install";
import { StreamDemo } from "./StreamDemo";

const data = benchmarks as Benchmarks;
const { byteMs, pauseMs } = DEMO_TIMING;
const last = trace.steps[trace.steps.length - 1];

describe("demoFrame", () => {
  it("shows one more byte every byteMs, a chunk at a time", () => {
    const first = trace.chunks[0];
    expect(demoFrame(trace, 0)).toEqual({ arrived: 1, chunk: 0, waiting: false, done: false });
    expect(demoFrame(trace, byteMs * (first.length - 1))).toEqual({ arrived: first.length, chunk: 0, waiting: false, done: false });
  });

  it("waits between chunks with nothing new on screen", () => {
    const first = trace.chunks[0];
    const typed = first.length * byteMs;
    expect(demoFrame(trace, typed)).toEqual({ arrived: first.length, chunk: 0, waiting: true, done: false });
    expect(demoFrame(trace, typed + pauseMs)).toEqual({ arrived: first.length + 1, chunk: 1, waiting: false, done: false });
  });

  it("ends on the finished document and stays there", () => {
    expect(demoDuration(trace)).toBe(trace.bytes.length * byteMs + (trace.chunks.length - 1) * pauseMs);
    expect(demoFrame(trace, demoDuration(trace) - 1).done).toBe(false);
    expect(demoFrame(trace, demoDuration(trace))).toEqual(demoEnd(trace));
    expect(demoFrame(trace, demoDuration(trace) * 10)).toEqual(demoEnd(trace));
  });

  it("never runs backwards within a pass", () => {
    let previous = 0;
    for (let ms = 0; ms < demoDuration(trace); ms += 7) {
      const { arrived } = demoFrame(trace, ms);
      expect(arrived).toBeGreaterThanOrEqual(previous);
      expect(arrived).toBeLessThanOrEqual(trace.bytes.length);
      previous = arrived;
    }
    expect(previous).toBe(trace.bytes.length);
  });
});

describe("demoValue", () => {
  it("is the recording's value for the last step whose bytes are all in", () => {
    expect(demoValue(trace, 0)).toBe(trace.steps[0].value);
    const step = trace.steps.find((s) => s.kind === "number" && !s.cut)!;
    const before = trace.steps[step.index - 1];
    expect(demoValue(trace, step.offset + step.length - 1)).toBe(before.value);
    expect(demoValue(trace, step.offset + step.length)).toBe(step.value);
  });

  it("ends on the finished value only once every byte is in", () => {
    expect(last.kind).toBe("finish");
    expect(demoValue(trace, trace.bytes.length)).toBe(last.value);
    expect(demoValue(trace, trace.bytes.length - 1)).not.toBe(last.value);
  });
});

describe("splitDocument", () => {
  it("splits the document where the bytes end", () => {
    for (const arrived of [0, 1, trace.chunks[0].length, trace.bytes.length]) {
      const { seen, unseen } = splitDocument(trace, arrived);
      expect(seen + unseen).toBe(trace.document);
    }
    expect(splitDocument(trace, trace.bytes.length).unseen).toBe("");
  });

  it("holds back a character the count cuts through", () => {
    const lead = trace.bytes.findIndex((byte) => byte >= 0xf0);
    expect(lead).toBeGreaterThan(0);
    const cut = splitDocument(trace, lead + 2);
    expect(cut.seen).toBe(splitDocument(trace, lead).seen);
    expect(cut.seen).not.toContain("\uFFFD");
    expect(splitDocument(trace, lead + 4).seen.length).toBe(cut.seen.length + 2);
  });
});

describe("headlines", () => {
  it("quotes the first payload's typed figure and the largest figure in the file", () => {
    const [first, best] = headlines(data);
    expect(first.payload).toBe(data.payloads[0]);
    expect(first.series.id).toBe("typed");
    expect(first.value).toBe(data.payloads[0].values.typed);
    const every = data.payloads.flatMap((p) => Object.values(p.values)).filter((v): v is number => v !== undefined);
    expect(best.value).toBe(Math.max(...every));
    expect(best.payload.values[best.series.id]).toBe(best.value);
  });

  it("quotes one figure when the first is also the largest", () => {
    const one: Benchmarks = { ...data, payloads: [{ ...data.payloads[0], values: { typed: 10, raw: 5 } }] };
    expect(headlines(one)).toHaveLength(1);
  });
});

describe("StreamDemo", () => {
  it("draws the finished document and value when nothing may move", () => {
    media.add("(prefers-reduced-motion: reduce)");
    render(<StreamDemo trace={trace} />);
    const wire = within(screen.getByRole("region", { name: "Bytes on the wire" }));
    expect(wire.getByText("complete")).toBeInTheDocument();
    expect(wire.getByText(`${trace.bytes.length} / ${trace.bytes.length} B`)).toBeInTheDocument();
    expect(wire.getByText(`chunk ${trace.chunks.length} of ${trace.chunks.length}`)).toBeInTheDocument();
    const shown = [...document.querySelectorAll(".demo-val:not(.sizer)")].map((e) => e.textContent);
    expect(shown).toEqual(
      valueRows(trace.model.members, last.value)
        .filter((row) => !row.container)
        .map((row) => valueText(row) ?? "nil")
    );
  });

  it("plays the recording from its first byte", () => {
    let tick: FrameRequestCallback = () => {};
    vi.stubGlobal("requestAnimationFrame", (callback: FrameRequestCallback) => ((tick = callback), 1));
    vi.stubGlobal("cancelAnimationFrame", () => {});
    const now = vi.spyOn(performance, "now").mockReturnValue(0);
    render(<StreamDemo trace={trace} />);
    const wire = within(screen.getByRole("region", { name: "Bytes on the wire" }));
    expect(wire.getByText("receiving")).toBeInTheDocument();
    expect(wire.getByText(`1 / ${trace.bytes.length} B`)).toBeInTheDocument();

    // Into the wait after the first chunk.
    const first = trace.chunks[0];
    now.mockReturnValue(first.length * byteMs + 1);
    act(() => tick(first.length * byteMs + 1));
    expect(wire.getByText("waiting for bytes")).toBeInTheDocument();
    expect(wire.getByText(`${first.length} / ${trace.bytes.length} B`)).toBeInTheDocument();
    now.mockRestore();
  });

  it("stops at the end of one pass, and plays again when asked", () => {
    const frames: FrameRequestCallback[] = [];
    vi.stubGlobal("requestAnimationFrame", (callback: FrameRequestCallback) => frames.push(callback));
    vi.stubGlobal("cancelAnimationFrame", () => {});
    const now = vi.spyOn(performance, "now").mockReturnValue(0);
    render(<StreamDemo trace={trace} />);
    const wire = within(screen.getByRole("region", { name: "Bytes on the wire" }));
    const replay = wire.getByRole("button", { name: "Replay" });
    expect(replay).toBeDisabled();

    act(() => frames[frames.length - 1](demoDuration(trace)));
    expect(wire.getByText("complete")).toBeInTheDocument();
    // Nothing further was scheduled: the demo is at rest.
    const scheduled = frames.length;
    expect(replay).toBeEnabled();

    fireEvent.click(replay);
    expect(wire.getByText(`1 / ${trace.bytes.length} B`)).toBeInTheDocument();
    expect(frames.length).toBe(scheduled + 1);
    now.mockRestore();
  });

  it("offers no replay when nothing may move", () => {
    media.add("(prefers-reduced-motion: reduce)");
    render(<StreamDemo trace={trace} />);
    expect(screen.queryByRole("button", { name: "Replay" })).toBeNull();
  });
});

describe("Hero", () => {
  it("quotes the chart's figures and holds a place for the demo until the recording is in", () => {
    const { container, rerender } = render(<Hero trace={null} />);
    for (const { value } of headlines(data)) expect(screen.getByText(formatValue(value))).toBeInTheDocument();
    expect(container.querySelector(".demo.skeleton")).toHaveAttribute("aria-busy", "true");
    rerender(<Hero trace={trace} />);
    expect(screen.getByRole("region", { name: "Bytes on the wire" })).toBeInTheDocument();
  });

  it("scrolls to the walkthrough and the chart rather than navigating", () => {
    const hash = window.location.hash;
    const target = document.createElement("div");
    target.id = "walkthrough";
    target.scrollIntoView = vi.fn();
    document.body.append(target);
    render(<Hero trace={null} />);
    fireEvent.click(screen.getByRole("button", { name: /Watch it parse/ }));
    expect(target.scrollIntoView).toHaveBeenCalled();
    expect(window.location.hash).toBe(hash);
    target.remove();
  });
});

describe("Install", () => {
  it("shows the dependency and copies it", async () => {
    const writeText = vi.fn(async () => {});
    vi.stubGlobal("navigator", { ...navigator, clipboard: { writeText } });
    render(<Install />);
    expect(screen.getByRole("region", { name: "Add it to your package." })).toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "Copy" }));
    expect(writeText).toHaveBeenCalledWith(DEPENDENCY);
    expect(await screen.findByRole("button", { name: "Copied" })).toBeInTheDocument();
  });
});
