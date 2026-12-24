import { act, fireEvent, render, screen, within } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";
import benchmarks from "../../content/benchmarks.json";
import { type Benchmarks, formatValue, headlines } from "../lib/throughput";
import { media } from "../test/setup";
import { walkthrough as trace } from "../test/fixtures";
import { valueRows, valueText } from "../walkthrough/lib/describe";
import { DEMO_PACE, START, advance, demoDuration, demoEnd, demoInside, demoValue, frameAt, splitDocument } from "./demo";
import { Hero } from "./Hero";
import { DEPENDENCY, Install } from "./Install";
import { StreamDemo } from "./StreamDemo";

const data = benchmarks as Benchmarks;
const pace = DEMO_PACE;
const total = trace.bytes.length;
const last = trace.steps[trace.steps.length - 1];
const first = trace.chunks[0];
/** How long `bytes` bytes take at the demo's pace. */
const ms = (bytes: number) => (bytes / pace.rate) * 1000;

describe("frameAt", () => {
  it("counts whole bytes and names the chunk the last one is in", () => {
    expect(frameAt(trace, 0)).toEqual({ arrived: 0, chunk: 0, waiting: true, done: false });
    expect(frameAt(trace, 1.9)).toEqual({ arrived: 1, chunk: 0, waiting: false, done: false });
    expect(frameAt(trace, first.length + 1)).toEqual({ arrived: first.length + 1, chunk: 1, waiting: false, done: false });
  });

  it("is waiting where a chunk ends, and done where the document does", () => {
    expect(frameAt(trace, first.length)).toEqual({ arrived: first.length, chunk: 0, waiting: true, done: false });
    expect(frameAt(trace, total)).toEqual({ arrived: total, chunk: trace.chunks.length - 1, waiting: false, done: true });
    expect(frameAt(trace, total + 50)).toEqual(demoEnd(trace));
    expect(frameAt(trace, -3).arrived).toBe(0);
  });
});

describe("advance", () => {
  it("moves at the pace's rate inside a chunk", () => {
    expect(advance(trace, START, ms(4), pace).bytes).toBeCloseTo(4);
    expect(advance(trace, START, 0, pace)).toEqual(START);
  });

  it("stops at the end of a chunk for the pause, then goes on", () => {
    const stopped = advance(trace, START, ms(first.length) + 10, pace);
    expect(stopped.bytes).toBe(first.length);
    expect(stopped.wait).toBeCloseTo(pace.pauseMs - 10);
    const waited = advance(trace, stopped, pace.pauseMs - 10 + ms(2), pace);
    expect(waited.bytes).toBeCloseTo(first.length + 2);
    expect(waited.wait).toBe(0);
  });

  it("ends on the finished document and stays there", () => {
    expect(demoDuration(trace)).toBeCloseTo(ms(total) + (trace.chunks.length - 1) * pace.pauseMs);
    expect(advance(trace, START, demoDuration(trace) - 5, pace).bytes).toBeLessThan(total);
    expect(advance(trace, START, demoDuration(trace) + 1, pace)).toEqual({ bytes: total, wait: 0 });
    expect(advance(trace, { bytes: total, wait: 0 }, 5000, pace)).toEqual({ bytes: total, wait: 0 });
  });

  it("gets to the same place in one step or in many", () => {
    let stepped = START;
    for (let at = 0; at < 3000; at += 16) stepped = advance(trace, stepped, 16, pace);
    const whole = advance(trace, START, Math.ceil(3000 / 16) * 16, pace);
    expect(stepped.bytes).toBeCloseTo(whole.bytes, 6);
    expect(stepped.wait).toBeCloseTo(whole.wait, 6);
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

describe("demoInside", () => {
  it("names the step a count stops part-way through, and none between two steps", () => {
    const string = trace.steps.find((step) => step.length > 2)!;
    expect(demoInside(trace, string.offset + 1)).toBe(string);
    expect(demoInside(trace, string.offset)).not.toBe(string);
    expect(demoInside(trace, string.offset + string.length)).not.toBe(string);
    expect(demoInside(trace, 0)).toBeNull();
    expect(demoInside(trace, total)).toBeNull();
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

  /** Stands in for the browser's frames: `run(ms)` plays that much time through the loop. */
  function frames() {
    let callback: FrameRequestCallback | null = null;
    let now = 0;
    let scheduled = 0;
    vi.stubGlobal("requestAnimationFrame", (next: FrameRequestCallback) => ((callback = next), ++scheduled));
    vi.stubGlobal("cancelAnimationFrame", () => (callback = null));
    const frame = (dt: number) => {
      now += dt;
      const due = callback;
      callback = null;
      if (due) act(() => due(now));
    };
    return {
      run(time: number) {
        frame(0);
        for (let left = time; left > 0; left -= 50) frame(Math.min(left, 50));
      },
      get scheduled() {
        return scheduled;
      },
      get pending() {
        return callback !== null;
      }
    };
  }

  it("plays the recording from before its first byte", () => {
    const clock = frames();
    render(<StreamDemo trace={trace} />);
    const wire = within(screen.getByRole("region", { name: "Bytes on the wire" }));
    expect(wire.getByText(`0 / ${total} B`)).toBeInTheDocument();
    clock.run(ms(3) + 1);
    expect(wire.getByText("receiving")).toBeInTheDocument();
    expect(wire.getByText(`3 / ${total} B`)).toBeInTheDocument();

    // Into the wait after the first chunk.
    clock.run(ms(first.length));
    expect(wire.getByText("waiting for bytes")).toBeInTheDocument();
    expect(wire.getByText(`${first.length} / ${total} B`)).toBeInTheDocument();
  });

  it("stops at the end of one pass, and plays again when asked", () => {
    const clock = frames();
    render(<StreamDemo trace={trace} />);
    const wire = within(screen.getByRole("region", { name: "Bytes on the wire" }));
    const replay = wire.getByRole("button", { name: "Replay" });
    expect(replay).toBeDisabled();

    clock.run(demoDuration(trace) + 100);
    expect(wire.getByText("complete")).toBeInTheDocument();
    // Nothing further is scheduled: the demo is at rest.
    expect(clock.pending).toBe(false);
    expect(replay).toBeEnabled();

    fireEvent.click(replay);
    expect(wire.getByText(`0 / ${total} B`)).toBeInTheDocument();
    expect(clock.pending).toBe(true);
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
