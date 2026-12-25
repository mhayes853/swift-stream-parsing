import { render, screen, within } from "@testing-library/react";
import { afterEach, beforeEach, expect, test, vi } from "vitest";
import { DocsPage } from "./DocsPage";
import { API_REFERENCE_URL } from "./links";

// jsdom has no scrollIntoView.
const scrolled: string[] = [];
const original = Element.prototype.scrollIntoView;

beforeEach(() => {
  scrolled.length = 0;
  Element.prototype.scrollIntoView = vi.fn(function (this: Element) {
    scrolled.push(this.id);
  });
});
afterEach(() => {
  Element.prototype.scrollIntoView = original;
});

test("every section is on the page and linked by its route", () => {
  render(<DocsPage section={null} />);
  const nav = screen.getByRole("navigation", { name: "Guide sections" });
  const links = within(nav).getAllByRole("link");
  expect(links.map((a) => a.getAttribute("href"))).toEqual([
    "#/docs/install",
    "#/docs/quick-start",
    "#/docs/streaming",
    "#/docs/macro",
    "#/docs/api"
  ]);
  for (const link of links) {
    const region = screen.getByRole("region", { name: link.textContent! });
    expect(`#/docs/${region.id}`).toBe(link.getAttribute("href"));
  }
  expect(scrolled).toEqual([]);
});

test("the routed section is scrolled into view, again when the route changes", () => {
  const { rerender } = render(<DocsPage section="streaming" />);
  expect(scrolled).toEqual(["streaming"]);
  expect(screen.getByRole("link", { name: "Streaming" })).toHaveAttribute("aria-current", "location");
  rerender(<DocsPage section="macro" />);
  expect(scrolled).toEqual(["streaming", "macro"]);
});

test("an unknown section shows the guide without scrolling", () => {
  render(<DocsPage section="nope" />);
  expect(screen.getByRole("heading", { level: 1, name: "Guide" })).toBeInTheDocument();
  expect(scrolled).toEqual([]);
});

test("the full expansion starts collapsed", () => {
  render(<DocsPage section={null} />);
  expect(screen.getByText(/Full expansion/).closest("details")).not.toHaveAttribute("open");
});

test("each module links to its page in the reference", () => {
  render(<DocsPage section={null} />);
  const api = screen.getByRole("region", { name: "API reference" });
  expect(within(api).getAllByRole("link").map((a) => a.getAttribute("href"))).toEqual(
    ["streamparsing", "streamparsingcore", "streamparsingmacrosupport"].map((m) => `${API_REFERENCE_URL}${m}/`)
  );
});
