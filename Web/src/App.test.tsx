import { act, render, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { useEffect } from "react";
import { App } from "./App";
import { useAppearance } from "./components/hooks";
import { API_REFERENCE_URL } from "./docs/links";
import { DEFAULT_LOOK, LOOKS, schemeKey } from "./lib/look";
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
      screen.getByRole("heading", { name: "Watch How it Works" }),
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

  it("keeps Flow’s headline intact while the lower headings still decode", () => {
    const { container } = render(<App />);
    const title = screen.getByRole("heading", { level: 1 });
    expect(title.textContent).toBe("Parse JSON that hasn’t finished arriving.");
    expect(title.querySelector(".arrive-ch")).toBeNull();
    expect(container.querySelector(".section-head .arrive-ch")).not.toBeNull();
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

  it("offers every look, applies the one chosen and remembers it", async () => {
    const user = userEvent.setup();
    render(<App />);
    const picker = screen.getByRole("combobox", { name: "Look" });
    expect(within(picker).getAllByRole("option").map((option) => option.textContent)).toEqual(LOOKS.map((look) => look.name));
    expect(picker).toHaveValue(DEFAULT_LOOK);
    expect(document.documentElement.dataset.look).toBe(DEFAULT_LOOK);

    const other = LOOKS[LOOKS.length - 1];
    await user.selectOptions(picker, other.name);
    expect(document.documentElement.dataset.look).toBe(other.id);
    expect(localStorage.getItem("look")).toBe(other.id);

    // The page is now in the scheme that look is designed in.
    expect(document.documentElement.dataset.theme).toBe(other.scheme);

    delete document.documentElement.dataset.look;
    delete document.documentElement.dataset.theme;
    localStorage.clear();
  });

  it("applies the new palette before a mounted illustration reads it for a still frame", async () => {
    const user = userEvent.setup();
    const paint = vi.fn();
    function StillFrame() {
      useEffect(() => {
        const { look, theme } = document.documentElement.dataset;
        paint(look, theme);
      }, []);
      return null;
    }
    function Picker() {
      const { look, chooseLook } = useAppearance();
      return look === "flow" ? <StillFrame /> : <button onClick={() => chooseLook("flow")}>Flow</button>;
    }
    document.documentElement.dataset.look = "tape";
    document.documentElement.dataset.theme = "light";
    try {
      render(<Picker />);
      await user.click(screen.getByRole("button", { name: "Flow" }));
      expect(paint).toHaveBeenCalledWith("flow", "dark");
    } finally {
      delete document.documentElement.dataset.look;
      delete document.documentElement.dataset.theme;
      localStorage.clear();
    }
  });

  it("toggles the colour scheme", async () => {
    const user = userEvent.setup();
    render(<App />);
    const toggle = screen.getByRole("button", { name: "Toggle colour scheme" });
    await user.click(toggle);
    const theme = document.documentElement.dataset.theme;
    expect(localStorage.getItem(schemeKey(DEFAULT_LOOK))).toBe(theme);
    await user.click(toggle);
    expect(document.documentElement.dataset.theme).not.toBe(theme);
    localStorage.clear();
  });
});
