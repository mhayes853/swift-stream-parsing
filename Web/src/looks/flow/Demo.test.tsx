import { act, fireEvent, render, screen, within } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";
import { demoValue } from "../../home/demo";
import { walkthrough as trace } from "../../test/fixtures";
import { media } from "../../test/setup";
import { valueRows, valueText } from "../../walkthrough/lib/describe";
import { FlowDemo } from "./Demo";
import { Divider } from "./Divider";
import { River } from "./River";
import { FLIGHT_MS } from "./pour";

const total = trace.bytes.length;
const [first, second] = trace.chunks;

/** Stands in for the browser's frames. Several loops run at once here, so every pending
 *  callback is called on each. */
function frames() {
  let due = new Map<number, FrameRequestCallback>();
  let now = 0;
  let count = 0;
  vi.stubGlobal("requestAnimationFrame", (next: FrameRequestCallback) => (due.set(++count, next), count));
  vi.stubGlobal("cancelAnimationFrame", (handle: number) => due.delete(handle));
  return {
    run(time: number) {
      for (let left = time; left > 0; left -= 20) {
        now += 20;
        const called = due;
        due = new Map();
        act(() => called.forEach((callback) => callback(now)));
      }
    },
    get pending() {
      return due.size > 0;
    }
  };
}

const wire = () => within(screen.getByRole("region", { name: "Bytes on the wire" }));
const count = (bytes: number) => wire().getByText(`${bytes} / ${total} B`);
const sendButton = () => wire().getByRole("button", { name: /^(Send next chunk|Start again)/ });
const values = () => [...document.querySelectorAll(".flow-val:not(.sizer)")].map((element) => element.textContent);
const expected = (bytes: number) =>
  valueRows(trace.model.members, demoValue(trace, bytes)).filter((row) => !row.container).map((row) => valueText(row) ?? "nil");
/** Longer than any chunk takes to run in and land. */
const SETTLE = 1200 + FLIGHT_MS;

describe("FlowDemo", () => {
  it("runs by itself, and counts a byte when it lands and not when it is sent", () => {
    const clock = frames();
    render(<FlowDemo trace={trace} />);
    expect(count(0)).toBeInTheDocument();
    clock.run(300);
    expect(document.querySelectorAll(".flow-ch.fly").length).toBeGreaterThan(5);
    expect(count(0)).toBeInTheDocument();
    expect(values()).toEqual(expected(0));
    clock.run(FLIGHT_MS + 100);
    expect(count(first.length)).toBeInTheDocument();
    expect(values()).toEqual(expected(first.length));
  });

  it("releases one chunk a press, and stops running by itself", () => {
    const clock = frames();
    render(<FlowDemo trace={trace} />);
    let landed = 0;
    for (const { length } of trace.chunks) {
      fireEvent.click(sendButton());
      clock.run(SETTLE);
      landed += length;
      expect(count(landed)).toBeInTheDocument();
      expect(values()).toEqual(expected(landed));
      expect(clock.pending).toBe(false);
    }
    expect(wire().getByRole("status")).toHaveTextContent("complete");
    // Finished: the next press starts the document over with its first chunk.
    fireEvent.click(sendButton());
    clock.run(SETTLE);
    expect(count(first.length)).toBeInTheDocument();
  });

  it("takes a press on the stream itself, and Space and Enter on it", () => {
    const clock = frames();
    render(<FlowDemo trace={trace} />);
    const stream = wire().getByRole("button", { name: /^The stream/ });
    fireEvent.click(stream);
    clock.run(SETTLE);
    expect(count(first.length)).toBeInTheDocument();
    fireEvent.keyDown(stream, { key: " " });
    clock.run(SETTLE);
    expect(count(second.offset + second.length)).toBeInTheDocument();
    fireEvent.keyDown(stream, { key: "Enter" });
    fireEvent.keyDown(stream, { key: "Enter", repeat: true });
    clock.run(SETTLE);
    expect(count(trace.chunks[3].offset)).toBeInTheDocument();
  });

  it("queues a chunk pressed for while one is running in", () => {
    const clock = frames();
    render(<FlowDemo trace={trace} />);
    fireEvent.click(sendButton());
    clock.run(60);
    fireEvent.click(sendButton());
    clock.run(SETTLE);
    expect(count(second.offset + second.length)).toBeInTheDocument();
  });

  it("goes to a chunk's end from its stone, forward and back, and runs on when asked", () => {
    const clock = frames();
    render(<FlowDemo trace={trace} />);
    fireEvent.click(wire().getByRole("button", { name: /chunk 6,/ }));
    clock.run(SETTLE);
    expect(count(trace.chunks[6].offset)).toBeInTheDocument();
    fireEvent.click(wire().getByRole("button", { name: /chunk 2,/ }));
    expect(count(trace.chunks[2].offset)).toBeInTheDocument();
    fireEvent.click(wire().getByRole("button", { name: "Let it run" }));
    clock.run(20000);
    expect(count(total)).toBeInTheDocument();
    fireEvent.click(wire().getByRole("button", { name: "Replay" }));
    expect(count(0)).toBeInTheDocument();
    clock.run(FLIGHT_MS + 400);
    expect(count(first.length)).toBeInTheDocument();
  });

  it("opens finished when nothing may move, and still answers a press at once", () => {
    media.add("(prefers-reduced-motion: reduce)");
    render(<FlowDemo trace={trace} />);
    expect(count(total)).toBeInTheDocument();
    expect(values()).toEqual(expected(total));
    expect(document.querySelectorAll(".flow-ch.fly")).toHaveLength(0);
    expect(wire().queryByRole("button", { name: "Replay" })).toBeNull();
    fireEvent.click(sendButton());
    expect(count(first.length)).toBeInTheDocument();
    fireEvent.click(sendButton());
    expect(count(second.offset + second.length)).toBeInTheDocument();
  });
});

describe("the river and the divider", () => {
  it("mount and unmount where there is no canvas to draw on", () => {
    const { container, unmount } = render(
      <>
        <River />
        <Divider label="Install" />
      </>
    );
    expect(container.querySelector("canvas")).toHaveAttribute("aria-hidden", "true");
    expect(container.querySelector("textPath")).toHaveTextContent("49 6E 73 74 61 6C 6C");
    expect(container.querySelector("path")!.getAttribute("d")).toMatch(/^M0/);
    unmount();
  });
});
