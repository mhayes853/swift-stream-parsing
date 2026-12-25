import { act, render, screen } from "@testing-library/react";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { TopBar } from "./TopBar";
import { FOLD_AT, lensMove } from "./lens";

// jsdom has no layout, so the observer is one the test drives.
let report: (entries: { target: Element; isIntersecting: boolean }[]) => void;

beforeEach(() => {
  vi.stubGlobal(
    "IntersectionObserver",
    class {
      constructor(callback: typeof report) {
        report = callback;
      }
      observe() {}
      disconnect() {}
    }
  );
});

function show(page: "home" | "docs" = "home") {
  return render(
    <>
      <TopBar page={page} repository="https://example.com" theme="dark" onSection={() => {}} onToggleTheme={() => {}} />
      <section id="walkthrough" />
      <section id="throughput" />
    </>
  );
}
const cross = (id: string, isIntersecting: boolean) => act(() => report([{ target: document.getElementById(id)!, isIntersecting }]));
const marked = () => screen.getAllByRole("button").filter((button) => button.hasAttribute("aria-current")).map((button) => button.textContent);

describe("TopBar", () => {
  it("marks the section being read, and none above the first", () => {
    const { container } = show();
    const lens = container.querySelector(".lens")!;
    expect(marked()).toEqual([]);
    expect(lens).not.toHaveClass("shown");
    cross("walkthrough", true);
    expect(marked()).toEqual(["Walkthrough"]);
    expect(lens).toHaveClass("shown");
    cross("walkthrough", false);
    cross("throughput", true);
    expect(marked()).toEqual(["Throughput"]);
    cross("throughput", false);
    expect(marked()).toEqual([]);
    expect(lens).not.toHaveClass("shown");
  });

  it("folds the name away once the page is scrolled, and keeps it for a screen reader", async () => {
    const { container } = show();
    const bar = container.querySelector(".topbar")!;
    expect(bar).not.toHaveClass("folded");
    vi.stubGlobal("scrollY", FOLD_AT + 40);
    act(() => void window.dispatchEvent(new Event("scroll")));
    await vi.waitFor(() => expect(bar).toHaveClass("folded"));
    expect(screen.getByRole("link", { name: "swift-stream-parsing" })).toBeInTheDocument();
  });
});

describe("lensMove", () => {
  it("has the edge in front leave first", () => {
    expect(lensMove(true).right).toBeLessThan(lensMove(true).left);
    expect(lensMove(false).left).toBeLessThan(lensMove(false).right);
  });
});
