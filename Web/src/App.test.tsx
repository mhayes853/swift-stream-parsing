import { act, render, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { App } from "./App";
import { API_REFERENCE_URL } from "./docs/links";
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
  it("opens on the hero, then the walkthrough, the chart and the install block", async () => {
    render(<App />);
    const parts = [
      screen.getByRole("heading", { level: 1, name: /Parse JSON that hasn’t finished arriving/ }),
      screen.getByTestId("walkthrough"),
      screen.getByTestId("throughput"),
      screen.getByRole("heading", { name: "Add it to your package." })
    ];
    for (let i = 1; i < parts.length; i++) {
      expect(parts[i - 1].compareDocumentPosition(parts[i])).toBe(Node.DOCUMENT_POSITION_FOLLOWING);
    }
    expect(screen.getByText(/mhayes853\/swift-stream-parsing"/)).toBeInTheDocument();
    expect(nav().getByRole("link", { name: "Walkthrough" })).toHaveAttribute("aria-current", "page");
    // The hero's loop appears once the recording is in.
    expect(await screen.findByRole("region", { name: "Bytes on the wire" })).toBeInTheDocument();
  });

  it("closes with the licence and the same links", () => {
    render(<App />);
    const footer = within(screen.getByRole("contentinfo"));
    expect(footer.getByText(/MIT licence/)).toBeInTheDocument();
    expect(footer.getByRole("link", { name: "API reference" })).toHaveAttribute("href", API_REFERENCE_URL);
  });

  it("links out to the API reference and the repository", () => {
    render(<App />);
    expect(nav().getByRole("link", { name: "API reference" })).toHaveAttribute("href", API_REFERENCE_URL);
    expect(nav().getByRole("link", { name: "GitHub" })).toHaveAttribute(
      "href",
      "https://github.com/mhayes853/swift-stream-parsing"
    );
  });

  it("follows a nav link to the guide, marks it current, and goes back", async () => {
    const user = userEvent.setup();
    render(<App />);
    await user.click(nav().getByRole("link", { name: "Docs" }));
    expect(await screen.findByTestId("docs")).toHaveTextContent("top");
    expect(window.location.hash).toBe("#/docs");
    expect(nav().getByRole("link", { name: "Docs" })).toHaveAttribute("aria-current", "page");
    expect(nav().getByRole("link", { name: "Walkthrough" })).not.toHaveAttribute("aria-current");

    act(() => window.history.back());
    await waitFor(() => expect(screen.getByTestId("walkthrough")).toBeInTheDocument());
  });

  it("opens the section a link names, and leaves the scrolling to the guide", () => {
    const scrollTo = vi.fn();
    vi.stubGlobal("scrollTo", scrollTo);
    window.history.replaceState(null, "", "#/docs/getting-started");
    render(<App />);
    expect(screen.getByTestId("docs")).toHaveTextContent("getting-started");
    expect(scrollTo).not.toHaveBeenCalled();
  });

  it("toggles the colour scheme", async () => {
    const user = userEvent.setup();
    render(<App />);
    const toggle = screen.getByRole("button", { name: "Toggle colour scheme" });
    await user.click(toggle);
    const theme = document.documentElement.dataset.theme;
    await user.click(toggle);
    expect(document.documentElement.dataset.theme).not.toBe(theme);
  });
});
