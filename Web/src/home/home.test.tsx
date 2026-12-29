import { fireEvent, render, screen } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";
import benchmarks from "../../content/benchmarks.json";
import { formatValue, headlines } from "../lib/throughput";
import { walkthrough as trace } from "../test/fixtures";
import { cutAt, demoValue, frameAt } from "./demo";
import { Hero } from "./Hero";

const total = trace.bytes.length;
const last = trace.steps[trace.steps.length - 1];
const first = trace.chunks[0];

describe("frameAt", () => {
  it("counts whole bytes and names the chunk the last one is in", () => {
    expect(frameAt(trace, 0)).toEqual({ arrived: 0, chunk: 0, waiting: true, done: false });
    expect(frameAt(trace, 1.9)).toEqual({ arrived: 1, chunk: 0, waiting: false, done: false });
    expect(frameAt(trace, first.length + 1)).toEqual({ arrived: first.length + 1, chunk: 1, waiting: false, done: false });
  });

  it("is waiting where a chunk ends, and done where the document does", () => {
    expect(frameAt(trace, first.length)).toEqual({ arrived: first.length, chunk: 0, waiting: true, done: false });
    expect(frameAt(trace, total)).toEqual({ arrived: total, chunk: trace.chunks.length - 1, waiting: false, done: true });
    expect(frameAt(trace, total + 50)).toEqual(frameAt(trace, total));
    expect(frameAt(trace, -3).arrived).toBe(0);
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

describe("cutAt", () => {
  it("names the token a chunk ended inside, and nothing anywhere else", () => {
    const string = trace.steps.find((step) => step.cut && step.kind === "escape")!;
    expect(cutAt(trace, string.offset + string.length)).toBe("an escape");
    expect(cutAt(trace, first.length)).toBeNull();
    expect(cutAt(trace, 1)).toBeNull();
  });
});

describe("Hero", () => {
  it("quotes the chart's figures and holds a place for the demo until the recording is in", () => {
    const { container, rerender } = render(<Hero trace={null} />);
    expect(headlines.map((h) => h.name)).toEqual(["Twitter", "LLM message"]);
    for (const { name, value } of headlines) {
      const payload = benchmarks.payloads.find((p) => p.name === name)!;
      expect(value).toBe(payload.decode[benchmarks.decoders.indexOf("StreamParsing")]);
      expect(screen.getByText(`${name} decode`)).toBeInTheDocument();
      expect(screen.getByText(formatValue(value))).toBeInTheDocument();
    }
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
