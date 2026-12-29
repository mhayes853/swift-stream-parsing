import { act, render, screen } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";
import { media } from "../test/setup";
import { Swap } from "./Swap";
import { SWAP_MS, direction, swapMs } from "./lib/swap";

describe("swapMs", () => {
  it("takes its full time in a beat long enough, and a share of a shorter one", () => {
    expect(swapMs(1500)).toBe(SWAP_MS);
    expect(swapMs(1000)).toBeLessThan(SWAP_MS);
    expect(swapMs(250)).toBeLessThan(250 / 2);
    expect(swapMs(250)).toBeGreaterThan(0);
    expect(swapMs(0)).toBe(0);
  });
});

describe("direction", () => {
  it("is forward for a later beat, back for an earlier one, and unchanged for the same", () => {
    expect(direction(3, 4)).toBe(1);
    expect(direction(40, 2)).toBe(-1);
    expect(direction(5, 5, -1)).toBe(-1);
    expect(direction(5, 5)).toBe(1);
  });
});

const slot = (container: HTMLElement) => container.querySelector<HTMLElement>(".wt-swap")!;
const items = (container: HTMLElement) => [...container.querySelectorAll<HTMLElement>(".wt-swap-item")];

describe("Swap", () => {
  it("draws what it is given, with nothing leaving", () => {
    const { container } = render(
      <Swap id="a" direction={1} ms={400}>
        <p>first</p>
      </Swap>
    );
    expect(items(container)).toHaveLength(1);
    expect(items(container)[0]).not.toHaveClass("in");
    expect(screen.getByText("first")).toBeInTheDocument();
  });

  it("keeps what was there while it leaves, hidden from a screen reader, then drops it", () => {
    vi.useFakeTimers();
    const { container, rerender } = render(
      <Swap id="a" direction={1} ms={400}>
        <p>first</p>
      </Swap>
    );
    rerender(
      <Swap id="b" direction={1} ms={400}>
        <p>second</p>
      </Swap>
    );
    const [leaving, arriving] = items(container);
    expect(leaving).toHaveClass("out");
    expect(leaving).toHaveTextContent("first");
    expect(leaving).toHaveAttribute("aria-hidden", "true");
    expect(leaving).toHaveAttribute("inert");
    expect(arriving).toHaveClass("in");
    expect(arriving).toHaveTextContent("second");
    act(() => void vi.advanceTimersByTime(399));
    expect(items(container)).toHaveLength(2);
    act(() => void vi.advanceTimersByTime(1));
    expect(items(container)).toHaveLength(1);
    expect(items(container)[0]).toHaveTextContent("second");
    expect(items(container)[0]).not.toHaveClass("in");
  });

  it("keeps the node that was drawn rather than drawing the old content again", () => {
    const { container, rerender } = render(
      <Swap id="a" direction={1} ms={400}>
        <p>first</p>
      </Swap>
    );
    const first = screen.getByText("first");
    rerender(
      <Swap id="b" direction={1} ms={400}>
        <p>second</p>
      </Swap>
    );
    expect(items(container)[0].firstElementChild).toBe(first);
  });

  it("updates content under the same id in place, and leaves with the last of it", () => {
    const { container, rerender } = render(
      <Swap id="a" direction={1} ms={400}>
        <p>frame 1</p>
      </Swap>
    );
    rerender(
      <Swap id="a" direction={1} ms={400}>
        <p>frame 2</p>
      </Swap>
    );
    expect(items(container)).toHaveLength(1);
    expect(items(container)[0]).toHaveTextContent("frame 2");
    rerender(
      <Swap id="b" direction={1} ms={400}>
        <p>next</p>
      </Swap>
    );
    expect(items(container)[0]).toHaveTextContent("frame 2");
  });

  it("goes the way the walkthrough moved", () => {
    const { container, rerender } = render(
      <Swap id="b" direction={1} ms={400}>
        <p>second</p>
      </Swap>
    );
    rerender(
      <Swap id="a" direction={-1} ms={400}>
        <p>first</p>
      </Swap>
    );
    expect(slot(container).style.getPropertyValue("--wt-way")).toBe("-1");
  });

  it("has one thing leaving at a time when it is changed again before the first has gone", () => {
    const { container, rerender } = render(
      <Swap id="a" direction={1} ms={400}>
        <p>first</p>
      </Swap>
    );
    for (const [id, text] of [["b", "second"], ["c", "third"], ["b", "second"]]) {
      rerender(
        <Swap id={id} direction={1} ms={400}>
          <p>{text}</p>
        </Swap>
      );
    }
    expect(items(container).map((item) => item.textContent)).toEqual(["third", "second"]);
  });

  it("replaces at once with no time to take, and under reduced motion", () => {
    const { container, rerender } = render(
      <Swap id="a" direction={1} ms={0}>
        <p>first</p>
      </Swap>
    );
    rerender(
      <Swap id="b" direction={1} ms={0}>
        <p>second</p>
      </Swap>
    );
    expect(items(container)).toHaveLength(1);
    media.add("(prefers-reduced-motion: reduce)");
    rerender(
      <Swap id="c" direction={1} ms={400}>
        <p>third</p>
      </Swap>
    );
    expect(items(container)).toHaveLength(1);
    expect(items(container)[0]).toHaveTextContent("third");
  });

  it("is as tall as what it holds now", () => {
    const height = vi.spyOn(HTMLElement.prototype, "offsetHeight", "get").mockReturnValue(120);
    const { container } = render(
      <Swap id="a" direction={1} ms={400}>
        <p>first</p>
      </Swap>
    );
    expect(slot(container).style.height).toBe("120px");
    height.mockRestore();
  });

  it("announces its content only when asked to", () => {
    const { container, rerender } = render(
      <Swap id="a" direction={1} ms={400} live>
        <p>first</p>
      </Swap>
    );
    expect(slot(container)).toHaveAttribute("aria-live", "polite");
    rerender(
      <Swap id="a" direction={1} ms={400}>
        <p>first</p>
      </Swap>
    );
    expect(slot(container)).not.toHaveAttribute("aria-live");
  });
});
