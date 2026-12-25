import { act, fireEvent, render, screen, within } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { demoValue } from "../../home/demo";
import { walkthrough as trace } from "../../test/fixtures";
import { media } from "../../test/setup";
import { valueRows, valueText } from "../../walkthrough/lib/describe";
import { FlowDemo } from "./Demo";
import { Divider } from "./Divider";
import { River } from "./River";
import { CLEAR_MS, ENTER_MS, FINISHED_MS, HOLD_MS, READ_RATE, links } from "./pour";

const total = trace.bytes.length;
const [first, second] = trace.chunks;
const changes = links(trace);

/** Stands in for the browser's frames and timers. Several loops run at once here, so every
 *  pending callback is called on each frame. */
function clock() {
  vi.useFakeTimers();
  let due = new Map<number, FrameRequestCallback>();
  let now = 0;
  let count = 0;
  vi.stubGlobal("requestAnimationFrame", (next: FrameRequestCallback) => (due.set(++count, next), count));
  vi.stubGlobal("cancelAnimationFrame", (handle: number) => due.delete(handle));
  const run = (time: number) => {
    for (let left = time; left > 0; left -= 20) {
      now += 20;
      act(() => {
        vi.advanceTimersByTime(20);
        const called = due;
        due = new Map();
        called.forEach((callback) => callback(now));
      });
    }
  };
  return {
    run,
    /** Runs until `bytes` are in and the reading has come to rest there. */
    until(bytes: number) {
      for (let spent = 0; spent < 20000; spent += 20) {
        run(20);
        const at = document.querySelector(".flow-count")!.textContent;
        if (at === `${bytes} / ${total} B` && !document.querySelector(".flow-demo.moving")) return;
      }
      throw new Error(`never came to rest at ${bytes} bytes`);
    }
  };
}
afterEach(() => vi.useRealTimers());

const wire = () => within(screen.getByRole("region", { name: "Bytes on the wire" }));
const count = (bytes: number) => wire().getByText(`${bytes} / ${total} B`);
const status = () => document.querySelector(".flow-status");
const packet = (index: number) => wire().getByRole("button", { name: new RegExp(`chunk ${index + 1},`) });
const values = () => [...document.querySelectorAll(".flow-val:not(.sizer)")].map((element) => element.textContent);
const expected = (bytes: number) =>
  valueRows(trace.model.members, demoValue(trace, bytes)).filter((row) => !row.container).map((row) => valueText(row) ?? "nil");
const lit = () => [...document.querySelectorAll(".flow-cell-b.lit")].map((element) => element.textContent).join("");
/** From the demo being in view to the first byte being read. */
const OPEN_MS = 240 + ENTER_MS;

describe("FlowDemo", () => {
  it("has a place for every chunk from the start, and nothing in them", () => {
    clock();
    render(<FlowDemo trace={trace} />);
    expect(wire().getAllByRole("listitem")).toHaveLength(trace.chunks.length);
    expect(document.querySelectorAll(".flow-packet.await")).toHaveLength(trace.chunks.length);
    expect(count(0)).toBeInTheDocument();
    expect(values()).toEqual(expected(0));
  });

  it("runs by itself: a chunk comes in whole, then is read", () => {
    const time = clock();
    render(<FlowDemo trace={trace} />);
    time.run(240 + ENTER_MS / 2);
    // On its way in: the packet is there and none of it counts yet.
    expect(packet(0)).toHaveClass("now");
    expect(count(0)).toBeInTheDocument();
    expect(document.querySelectorAll(".flow-cell-b.read")).toHaveLength(0);
    time.run(ENTER_MS / 2 + 100);
    expect(document.querySelectorAll(".flow-cell-b.read").length).toBeGreaterThan(0);
    expect(document.querySelectorAll(".flow-cell-b.head")).toHaveLength(1);
    time.until(first.length);
    time.run(700);
    expect(packet(0)).toHaveClass("in");
    expect(packet(1)).not.toHaveClass("await");
  });

  it("stops the reading where the value changes, and marks the bytes and what they added", () => {
    const time = clock();
    render(<FlowDemo trace={trace} />);
    const [change] = changes;
    time.run(OPEN_MS + (change.end / READ_RATE) * 1000 + 100);
    expect(count(change.end)).toBeInTheDocument();
    time.run(HOLD_MS - 160);
    expect(count(change.end)).toBeInTheDocument();
    expect(values()).toEqual(expected(change.end));
    expect(lit()).toBe(change.changes[0].after);
    const field = document.querySelector(`[data-path="${change.changes[0].path}"]`)!;
    expect(field).toHaveClass("hit");
    expect(field.querySelector(".flow-fresh")).toHaveTextContent(change.changes[0].after);
    time.until(first.length);
    expect(count(first.length)).toBeInTheDocument();
  });

  it("goes through every chunk with no controls, holds the finished value, clears and starts again", () => {
    const time = clock();
    render(<FlowDemo trace={trace} />);
    expect(screen.queryByRole("button", { name: /send|again|replay|run/i })).toBeNull();
    for (let pass = 0; pass < 2; pass++) {
      for (const { offset, length } of trace.chunks) {
        time.until(offset + length);
        expect(values()).toEqual(expected(offset + length));
      }
      expect(status()).toHaveTextContent("complete");
      time.run(FINISHED_MS - 100);
      expect(count(total)).toBeInTheDocument();
      expect(document.querySelector(".flow-demo")).not.toHaveClass("clearing");
      time.run(200);
      expect(document.querySelector(".flow-demo")).toHaveClass("clearing");
      time.run(CLEAR_MS);
      expect(document.querySelector(".flow-demo")).not.toHaveClass("clearing");
      expect(count(0)).toBeInTheDocument();
      expect(values()).toEqual(expected(0));
    }
  });

  it("says which chunk is being read, and what a chunk ended inside, without announcing it", () => {
    const time = clock();
    render(<FlowDemo trace={trace} />);
    expect(status()).toHaveTextContent("waiting for bytes");
    expect(wire().queryByRole("status")).toBeNull();
    time.run(OPEN_MS + 100);
    expect(status()).toHaveTextContent("reading chunk 1");
    time.until(first.length);
    expect(status()).toHaveTextContent(/^chunk 1 read$/);
    // The second chunk ends part-way through an escape.
    time.until(second.offset + second.length);
    expect(trace.steps.find((step) => step.offset + step.length === second.offset + second.length && step.length > 0)!.cut).toBe(true);
    expect(status()).toHaveTextContent("chunk 2 read, inside an escape");
  });

  it("goes to a chunk's end from its packet, forward and back, and runs on from there", () => {
    const time = clock();
    render(<FlowDemo trace={trace} />);
    fireEvent.click(packet(5));
    time.until(trace.chunks[6].offset);
    fireEvent.click(packet(1));
    expect(count(trace.chunks[2].offset)).toBeInTheDocument();
    expect(values()).toEqual(expected(trace.chunks[2].offset));
    time.until(trace.chunks[3].offset);
    // Pressed while the finished document is clearing, it is not cleared.
    fireEvent.click(packet(trace.chunks.length - 1));
    time.until(total);
    time.run(FINISHED_MS + 100);
    expect(document.querySelector(".flow-demo")).toHaveClass("clearing");
    fireEvent.click(packet(0));
    expect(document.querySelector(".flow-demo")).not.toHaveClass("clearing");
    time.run(CLEAR_MS);
    expect(count(first.length)).toBeInTheDocument();
  });

  it("carries what a change added from its bytes to its field, and drops it once it has landed", () => {
    const time = clock();
    // The page has no layout here: every box is given one, so there is a line to draw.
    const box = { left: 10, top: 10, right: 110, bottom: 30, width: 100, height: 20, x: 10, y: 10, toJSON: () => ({}) };
    vi.spyOn(Element.prototype, "getBoundingClientRect").mockReturnValue(box);
    render(<FlowDemo trace={trace} />);
    const [change] = changes;
    time.run(OPEN_MS + (change.end / READ_RATE) * 1000 + 100);
    const carry = document.querySelector(".flow-carry")!;
    expect(carry).toHaveTextContent(change.changes[0].after);
    expect(document.querySelector(".flow-beam")!.getAttribute("d")).toMatch(/^M/);
    expect(document.querySelector(".flow-fresh")).toHaveClass("carried");
    // It goes when it has landed and its line has faded. The mark it left stays as it is.
    time.run(HOLD_MS + 500);
    expect(document.querySelector(".flow-carry")).toBeNull();
    expect(document.querySelector(".flow-beam")).toBeNull();
    expect(document.querySelector(`[data-path="${change.changes[0].path}"] .flow-fresh`)).toHaveClass("carried");
    fireEvent.click(packet(6));
    time.until(trace.chunks[7].offset);
    // The changes the jump passed land too, before the next chunk is read.
    time.run(HOLD_MS + 500);
    expect(document.querySelector(".flow-carry")).toBeNull();
    vi.restoreAllMocks();
  });

  it("draws the finished connections on mount and follows hover and keyboard focus without seeking", () => {
    media.add("(prefers-reduced-motion: reduce)");
    const box = new DOMRect(10, 10, 100, 20);
    const measure = vi.spyOn(Element.prototype, "getBoundingClientRect").mockReturnValue(box);
    render(<FlowDemo trace={trace} />);
    measure.mockRestore();
    const drawn = document.querySelectorAll(".flow-connections path[d]");
    expect(drawn.length).toBeGreaterThan(0);
    const selected = () => [...document.querySelectorAll(".flow-member.selected")].map((node) => node.getAttribute("data-path"));
    fireEvent.focus(packet(0));
    expect(selected()).toEqual([changes[0].changes[0].path]);
    fireEvent.pointerOver(packet(1));
    expect(selected()).toHaveLength(2);
    expect(document.querySelectorAll(".flow-connections .selected")).toHaveLength(2);
    fireEvent.pointerOut(packet(1));
    fireEvent.blur(packet(0));
    expect(selected()).toEqual([]);
    expect(count(total)).toBeInTheDocument();
    fireEvent.click(packet(0));
    expect(document.querySelectorAll(".flow-connections path")).toHaveLength(1);
  });

  it("opens finished when nothing may move, and still answers a press at once", () => {
    media.add("(prefers-reduced-motion: reduce)");
    render(<FlowDemo trace={trace} />);
    expect(count(total)).toBeInTheDocument();
    expect(values()).toEqual(expected(total));
    expect(document.querySelectorAll(".flow-packet.in")).toHaveLength(trace.chunks.length);
    expect(document.querySelector(".flow-carry")).toBeNull();
    fireEvent.click(packet(0));
    expect(count(first.length)).toBeInTheDocument();
    fireEvent.click(packet(1));
    expect(count(second.offset + second.length)).toBeInTheDocument();
  });
});

describe("the river and the divider", () => {
  it("mount and unmount where there is no canvas to draw on", () => {
    const { container, unmount } = render(
      <>
        <River />
        <Divider />
      </>
    );
    expect(container.querySelector("canvas")).toHaveAttribute("aria-hidden", "true");
    expect(container.querySelector(".flow-divider")).toHaveTextContent(/^$/);
    expect(container.querySelector(".flow-divider path")!.getAttribute("d")).toMatch(/^M0/);
    unmount();
  });
});
