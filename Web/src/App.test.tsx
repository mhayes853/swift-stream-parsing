import { act, render, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { App } from "./App";
import { DEFAULT_THEME, THEME_KEY } from "./lib/theme";
import { serveGenerated } from "./test/fixtures";

// The shell and the home page only; each of these has its own tests.
vi.mock("./walkthrough/Walkthrough", () => ({ Walkthrough: () => <div data-testid="walkthrough" /> }));
vi.mock("./components/ThroughputChart", () => ({ ThroughputChart: () => <div data-testid="throughput" /> }));
vi.mock("./docs/DocsPage", () => ({
  DocsPage: ({ section }: { section: string | null }) => <div data-testid="docs">{section ?? "top"}</div>
}));

beforeEach(() => {
  serveGenerated();
});

const nav = () => within(screen.getByRole("navigation", { name: "Site" }));

describe("App", () => {
  it("opens on the hero, then the walkthrough and the chart", async () => {
    render(<App />);
    const parts = [
      screen.getByRole("heading", { level: 1, name: /Parse JSON that hasn’t finished arriving/ }),
      screen.getByRole("heading", { name: "Watch How it Works" }),
      screen.getByTestId("walkthrough"),
      screen.getByTestId("throughput")
    ];
    for (let i = 1; i < parts.length; i++) {
      expect(parts[i - 1].compareDocumentPosition(parts[i])).toBe(Node.DOCUMENT_POSITION_FOLLOWING);
    }
    // The hero's loop appears once the recording is in.
    expect(await screen.findByRole("region", { name: "Bytes on the wire" })).toBeInTheDocument();
  });

  it("keeps the headline intact while the lower headings still decode", () => {
    const { container } = render(<App />);
    const title = screen.getByRole("heading", { level: 1 });
    expect(title.textContent).toBe("Parse JSON that hasn’t finished arriving.");
    expect(title.querySelector(".arrive-ch")).toBeNull();
    expect(container.querySelector(".section-head .arrive-ch")).not.toBeNull();
  });

  it("closes with the licence and the repository", () => {
    render(<App />);
    const footer = within(screen.getByRole("contentinfo"));
    expect(footer.getByText(/MIT licence/)).toBeInTheDocument();
    expect(footer.getAllByRole("link").map((link) => link.textContent)).toEqual(["GitHub"]);
  });

  it("keeps the top bar to the page's sections and the repository", () => {
    render(<App />);
    expect(nav().getAllByRole("button").map((button) => button.textContent)).toEqual(["Walkthrough", "Throughput"]);
    expect(nav().getAllByRole("link")).toEqual([nav().getByRole("link", { name: "GitHub" })]);
    expect(nav().getByRole("link", { name: "GitHub" })).toHaveAttribute(
      "href",
      "https://github.com/mhayes853/swift-stream-parsing"
    );
  });

  it("goes to a section from the top bar, from the guide as well", async () => {
    const user = userEvent.setup();
    const into = vi.spyOn(Element.prototype, "scrollIntoView").mockImplementation(function (this: Element) {
      reached.push(this.id);
    });
    const reached: string[] = [];
    try {
      render(<App />);
      await user.click(nav().getByRole("button", { name: "Throughput" }));
      expect(reached).toEqual(["throughput"]);
      act(() => void (window.location.hash = "#/docs"));
      await screen.findByTestId("docs");
      await user.click(nav().getByRole("button", { name: "Walkthrough" }));
      await waitFor(() => expect(reached).toEqual(["throughput", "walkthrough"]));
      expect(screen.getByTestId("walkthrough")).toBeInTheDocument();
    } finally {
      into.mockRestore();
    }
  });

  it("links to neither the guide nor the API reference", () => {
    render(<App />);
    for (const link of screen.getAllByRole("link")) expect(link.getAttribute("href")).not.toMatch(/docs|api\//);
  });

  it("opens the guide at its address and goes back", async () => {
    render(<App />);
    act(() => void (window.location.hash = "#/docs"));
    expect(await screen.findByTestId("docs")).toHaveTextContent("top");
    expect(window.location.hash).toBe("#/docs");

    act(() => window.history.back());
    await waitFor(() => expect(screen.getByTestId("walkthrough")).toBeInTheDocument());
  });

  it("opens the section a link names, and leaves the scrolling to the guide", async () => {
    const scrollTo = vi.fn();
    vi.stubGlobal("scrollTo", scrollTo);
    window.history.replaceState(null, "", "#/docs/getting-started");
    render(<App />);
    expect(await screen.findByTestId("docs")).toHaveTextContent("getting-started");
    expect(scrollTo).not.toHaveBeenCalled();
  });

  it("toggles the colour scheme, and remembers it", async () => {
    const user = userEvent.setup();
    try {
      render(<App />);
      expect(document.documentElement.dataset.theme).toBe(DEFAULT_THEME);
      const toggle = screen.getByRole("button", { name: "Toggle colour scheme" });
      await user.click(toggle);
      expect(document.documentElement.dataset.theme).toBe("light");
      expect(localStorage.getItem(THEME_KEY)).toBe("light");
      await user.click(toggle);
      expect(document.documentElement.dataset.theme).toBe(DEFAULT_THEME);
    } finally {
      delete document.documentElement.dataset.theme;
      localStorage.clear();
    }
  });
});
