import { fireEvent, render, screen } from "@testing-library/react";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { Faces } from "./Faces";
import { DEFAULT_FACE, FACES, FACE_KEY, chooseFace, parseFace } from "./face";

/** A file under `src`, as text. The tests run from the site's root. */
const source = (...path: string[]) => readFileSync(join(process.cwd(), "src", ...path), "utf8");

describe("chooseFace", () => {
  it("takes the one a link names, then the one remembered, then the default", () => {
    expect(chooseFace("?face=unbounded", "grotesk")).toBe("unbounded");
    expect(chooseFace("?look=flow", "grotesk")).toBe("grotesk");
    expect(chooseFace("?face=serif", null)).toBe(DEFAULT_FACE);
    expect(parseFace("comic")).toBeNull();
  });

  it("has rules for every face but the default, which the tokens set", () => {
    const look = source("looks", "flow", "look.css");
    for (const { id } of FACES.slice(1)) expect(look).toContain(`&[data-face="${id}"]`);
    expect(look).not.toContain(`&[data-face="${DEFAULT_FACE}"]`);
    expect(source("looks", "flow", "tokens.css")).toContain('--font-display: "Sora Variable"');
  });

  it("loads every face from the page's own origin", () => {
    const main = source("main.tsx");
    for (const name of ["sora", "space-grotesk", "unbounded"]) expect(main).toContain(`@fontsource-variable/${name}`);
  });
});

describe("Faces", () => {
  it("sets the face on the document, remembers it, and leaves nothing behind", () => {
    const { unmount } = render(<Faces />);
    const root = document.documentElement;
    expect(root.dataset.face).toBeUndefined();
    expect(screen.getByRole("button", { name: "Sora" })).toHaveAttribute("aria-pressed", "true");
    fireEvent.click(screen.getByRole("button", { name: "Unbounded" }));
    expect(root.dataset.face).toBe("unbounded");
    expect(localStorage.getItem(FACE_KEY)).toBe("unbounded");
    expect(screen.getByRole("button", { name: "Unbounded" })).toHaveAttribute("aria-pressed", "true");
    fireEvent.click(screen.getByRole("button", { name: "Sora" }));
    expect(root.dataset.face).toBeUndefined();
    fireEvent.click(screen.getByRole("button", { name: "Space Grotesk" }));
    unmount();
    expect(root.dataset.face).toBeUndefined();
    localStorage.removeItem(FACE_KEY);
  });

  it("opens in the face remembered", () => {
    localStorage.setItem(FACE_KEY, "grotesk");
    const { unmount } = render(<Faces />);
    expect(document.documentElement.dataset.face).toBe("grotesk");
    unmount();
    localStorage.removeItem(FACE_KEY);
  });
});
