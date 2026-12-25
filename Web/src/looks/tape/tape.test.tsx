import { fireEvent, render, screen, within } from "@testing-library/react";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { demoValue } from "../../home/demo";
import { walkthrough as trace } from "../../test/fixtures";
import { media } from "../../test/setup";
import { valueRows, valueText } from "../../walkthrough/lib/describe";
import { TapeRule } from "./Divider";
import { punchMask } from "./Punched";
import { FEED_ROW, SPEEDS, digits, glide, holes, knobAt, meterLit, printed, tapeBytes, tapeLayout, tapeX } from "./tape";
import { TapeDemo } from "./TapeDemo";

const total = trace.bytes.length;
const layout = tapeLayout(trace, 22, 30);
const [first, second] = trace.chunks;

describe("tapeLayout", () => {
  it("lays the chunks end to end with a splice between each two", () => {
    expect(layout.starts[0]).toBe(0);
    expect(layout.starts[1]).toBe(first.length * 22 + 30);
    expect(layout.width).toBe(total * 22 + (trace.chunks.length - 1) * 30);
  });
});

describe("tapeX and tapeBytes", () => {
  it("agree on where every byte is", () => {
    for (let bytes = 0; bytes <= total; bytes += 0.5) expect(tapeBytes(trace, layout, tapeX(trace, layout, bytes))).toBeCloseTo(bytes);
  });

  it("rest on the near side of a splice at the end of a chunk", () => {
    expect(tapeX(trace, layout, first.length)).toBe(first.length * 22);
    expect(tapeX(trace, layout, first.length + 1)).toBe(layout.starts[1] + 22);
  });

  it("hold the count across a splice, where nothing new is under the head", () => {
    const end = first.length * 22;
    expect(tapeBytes(trace, layout, end + 1)).toBe(first.length);
    expect(tapeBytes(trace, layout, end + 30)).toBe(first.length);
    expect(tapeBytes(trace, layout, end + 30 + 11)).toBeCloseTo(second.offset + 0.5);
  });

  it("stay on the tape", () => {
    expect(tapeBytes(trace, layout, -50)).toBe(0);
    expect(tapeBytes(trace, layout, layout.width + 50)).toBe(total);
  });
});

describe("holes", () => {
  it("punches a hole for each bit that is set, channel 8 at the top and the feed row skipped", () => {
    expect(holes(0x00)).toEqual([]);
    expect(holes(0x80)).toEqual([0]);
    expect(holes(0x01)).toEqual([8]);
    // `{` is 0111 1011.
    expect(holes("{".charCodeAt(0))).toEqual([1, 2, 3, 4, 7, 8]);
    for (let byte = 0; byte < 256; byte++) {
      const rows = holes(byte);
      expect(rows).not.toContain(FEED_ROW);
      expect(rows.length).toBe(byte.toString(2).replaceAll("0", "").length);
    }
  });
});

describe("printed", () => {
  it("prints the character where there is one and the byte where there is not", () => {
    expect(printed(0x7b)).toEqual({ text: "{", hex: false });
    expect(printed(0x20)).toEqual({ text: "20", hex: true });
    expect(printed(0xf0)).toEqual({ text: "F0", hex: true });
  });
});

describe("glide", () => {
  it("coasts on, slows, and stops", () => {
    let state = { x: 0, velocity: 900 };
    let frames = 0;
    while (state.velocity !== 0 && frames++ < 1000) {
      const next = glide(state.x, state.velocity, 16);
      expect(next.x).toBeGreaterThan(state.x);
      expect(Math.abs(next.velocity)).toBeLessThan(Math.abs(state.velocity));
      state = next;
    }
    expect(state.velocity).toBe(0);
    // Friction decides how far a throw carries: a little short of velocity / friction.
    expect(state.x).toBeGreaterThan(200);
    expect(state.x).toBeLessThan(900 / 3.6);
  });

  it("runs the other way for a throw the other way", () => {
    expect(glide(100, -900, 16).x).toBeLessThan(100);
  });
});

describe("the gauges", () => {
  it("turn the knob one detent for each 26 pixels, up for faster, and stop at the ends", () => {
    expect(knobAt(1, 0)).toBe(1);
    expect(knobAt(1, -26)).toBe(2);
    expect(knobAt(1, 30)).toBe(0);
    expect(knobAt(1, -500)).toBe(SPEEDS.length - 1);
    expect(knobAt(1, 500)).toBe(0);
  });

  it("light more of the meter the faster the tape moves, either way", () => {
    expect(meterLit(0)).toBe(0);
    expect(meterLit(16)).toBeGreaterThan(0);
    expect(meterLit(132)).toBeGreaterThan(meterLit(16));
    expect(meterLit(-132)).toBe(meterLit(132));
    expect(meterLit(1e6)).toBe(14);
  });

  it("show the count on wheels with leading zeros", () => {
    expect(digits(7, 3)).toEqual([0, 0, 7]);
    expect(digits(246, 3)).toEqual([2, 4, 6]);
    expect(digits(5000, 3)).toEqual([9, 9, 9]);
  });
});

describe("punchMask", () => {
  it("is a column for each character of the label and one of blank tape", () => {
    const mask = punchMask("AB", 14);
    expect(mask.width).toBe(3 * 14);
    expect(mask.url).toMatch(/^url\("data:image\/svg\+xml,/);
  });

  it("names the section it opens", () => {
    render(<TapeRule label="Throughput" />);
    expect(screen.getByText("Throughput")).toBeInTheDocument();
  });
});

describe("TapeDemo", () => {
  // No frames run unless a test plays them: the tape is where the test puts it.
  beforeEach(() => {
    vi.stubGlobal("requestAnimationFrame", () => 0);
    vi.stubGlobal("cancelAnimationFrame", () => {});
  });

  const deck = () => within(screen.getByRole("region", { name: "Bytes on the wire" }));
  const tape = () => screen.getByRole("slider", { name: "Bytes fed to the parser" });
  const shown = () => [...document.querySelectorAll(".tape-val:not(.sizer)")].map((cell) => cell.textContent);
  const valueAt = (arrived: number) =>
    valueRows(trace.model.members, demoValue(trace, arrived))
      .filter((row) => !row.container)
      .map((row) => valueText(row) ?? "nil");

  it("opens before the first byte with nothing readable", () => {
    render(<TapeDemo trace={trace} />);
    expect(tape()).toHaveAttribute("aria-valuenow", "0");
    expect(tape()).toHaveAttribute("aria-valuemax", String(total));
    expect(screen.getByText(`0 / ${total} B`)).toBeInTheDocument();
    expect(shown()).toEqual(valueAt(0));
    expect(deck().getByText("drag the tape")).toBeInTheDocument();
  });

  it("steps a byte or a chunk from the keyboard, and says where the tape is held", () => {
    render(<TapeDemo trace={trace} />);
    fireEvent.keyDown(tape(), { key: "ArrowRight" });
    expect(screen.getByText(`1 / ${total} B`)).toBeInTheDocument();
    expect(screen.getByText("held between tokens")).toBeInTheDocument();
    fireEvent.keyDown(tape(), { key: "ArrowRight" });
    fireEvent.keyDown(tape(), { key: "ArrowRight" });
    expect(screen.getByText("held inside a key")).toBeInTheDocument();

    fireEvent.keyDown(tape(), { key: "PageDown" });
    expect(screen.getByText(`${first.length} / ${total} B`)).toBeInTheDocument();
    expect(screen.getByText("held at the end of chunk 1")).toBeInTheDocument();
    expect(shown()).toEqual(valueAt(first.length));

    fireEvent.keyDown(tape(), { key: "End" });
    expect(screen.getByText("complete")).toBeInTheDocument();
    expect(shown()).toEqual(valueAt(total));
    fireEvent.keyDown(tape(), { key: "PageUp" });
    expect(tape()).toHaveAttribute("aria-valuenow", String(trace.chunks[trace.chunks.length - 1].offset));
    fireEvent.keyDown(tape(), { key: "Home" });
    expect(screen.getByText("tape at the start")).toBeInTheDocument();
    // The hint goes once the reader has moved the tape.
    expect(deck().queryByText("drag the tape")).toBeNull();
  });

  it("feeds the bytes dragged past the head, and takes them back", () => {
    render(<TapeDemo trace={trace} />);
    fireEvent.pointerDown(tape(), { button: 0, pointerId: 1, clientX: 600 });
    fireEvent.pointerMove(tape(), { pointerId: 1, clientX: 600 - 22 * 6 });
    expect(tape()).toHaveAttribute("aria-valuenow", "6");
    expect(shown()).toEqual(valueAt(6));
    fireEvent.pointerMove(tape(), { pointerId: 1, clientX: 600 - 22 * 2 });
    expect(tape()).toHaveAttribute("aria-valuenow", "2");
    fireEvent.pointerUp(tape(), { pointerId: 1, clientX: 600 - 22 * 2 });
    fireEvent.pointerMove(tape(), { pointerId: 1, clientX: 0 });
    expect(tape()).toHaveAttribute("aria-valuenow", "2");
  });

  it("feeds a chunk at a time from the key, and winds back", () => {
    render(<TapeDemo trace={trace} />);
    fireEvent.click(screen.getByRole("button", { name: "Feed the next chunk" }));
    fireEvent.click(screen.getByRole("button", { name: "Feed the next chunk" }));
    expect(tape()).toHaveAttribute("aria-valuenow", String(second.offset + second.length));
    fireEvent.click(screen.getByRole("button", { name: "Rewind" }));
    expect(tape()).toHaveAttribute("aria-valuenow", "0");
    expect(screen.getByRole("button", { name: "Rewind" })).toBeDisabled();
  });

  it("turns the speed knob by a click or the arrow keys", () => {
    render(<TapeDemo trace={trace} />);
    const knob = screen.getByRole("slider", { name: "Tape speed" });
    const start = Number(knob.getAttribute("aria-valuenow"));
    fireEvent.keyDown(knob, { key: "ArrowUp" });
    expect(knob).toHaveAttribute("aria-valuenow", String(start + 1));
    expect(knob).toHaveAttribute("aria-valuetext", `${SPEEDS[start + 1]} bytes a second`);
    fireEvent.pointerDown(knob, { pointerId: 1, clientY: 100 });
    fireEvent.pointerUp(knob, { pointerId: 1, clientY: 100 });
    expect(knob).toHaveAttribute("aria-valuenow", "0");
  });

  it("runs by itself and pauses", () => {
    render(<TapeDemo trace={trace} />);
    expect(screen.getByRole("button", { name: "Pause" })).toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "Pause" }));
    expect(screen.getByRole("button", { name: "Play" })).toBeInTheDocument();
  });

  it("is drawn finished, with no transport, when nothing may move", () => {
    media.add("(prefers-reduced-motion: reduce)");
    render(<TapeDemo trace={trace} />);
    expect(screen.getByText("complete")).toBeInTheDocument();
    expect(screen.getByText(`${total} / ${total} B`)).toBeInTheDocument();
    expect(shown()).toEqual(valueAt(total));
    expect(screen.queryByRole("button", { name: /Play|Pause|Replay/ })).toBeNull();
    expect(screen.queryByRole("slider", { name: "Tape speed" })).toBeNull();
    // The tape can still be moved by hand.
    fireEvent.keyDown(tape(), { key: "Home" });
    expect(tape()).toHaveAttribute("aria-valuenow", "0");
  });
});
