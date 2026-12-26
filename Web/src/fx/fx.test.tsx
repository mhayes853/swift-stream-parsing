import { render, screen } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { frames } from "../test/frames";
import { media } from "../test/setup";
import { Arrive } from "./Arrive";
import { ARRIVAL_RATE, NOISE_MS, arrivalDuration, glyphState, glyphWords } from "./glyphs";
import { easeVelocity } from "./scroll";

describe("glyphWords", () => {
  it("splits text into words of characters, counting the spaces between them", () => {
    const words = glyphWords("it’s in");
    expect(words.map((word) => word.map((glyph) => glyph.char).join(""))).toEqual(["it’s", "in"]);
    expect(words[1][0].index).toBe(5);
  });
});

describe("glyphState", () => {
  it("runs noise through a place just before the character that lands there", () => {
    const lands = (3 / ARRIVAL_RATE) * 1000;
    expect(glyphState(3, lands - 1)).toEqual({ state: "pending" });
    expect(glyphState(3, lands).state).toBe("noise");
    expect(glyphState(3, lands + NOISE_MS)).toEqual({ state: "in" });
    expect(glyphState(11, arrivalDuration(12))).toEqual({ state: "in" });
    // The noise changes while it shows.
    const glyphs = new Set<string>();
    for (let ms = lands; ms < lands + NOISE_MS; ms += 10) {
      const state = glyphState(3, ms);
      if (state.state === "noise") glyphs.add(state.glyph);
    }
    expect(glyphs.size).toBeGreaterThan(1);
  });
});

describe("easeVelocity", () => {
  it("closes on a new sample over time and comes to rest at zero", () => {
    expect(easeVelocity(0, 1000, 0)).toBe(0);
    const eased = easeVelocity(0, 1000, 140, 140);
    expect(eased).toBeGreaterThan(600);
    expect(eased).toBeLessThan(700);
    expect(easeVelocity(0.6, 0, 100)).toBe(0);
  });
});

describe("Arrive", () => {
  const heading = () =>
    render(
      <h2>
        <Arrive>Every byte.</Arrive>
      </h2>
    );

  it("is read once by a screen reader, however it is drawn", () => {
    heading();
    expect(screen.getByRole("heading", { name: "Every byte." })).toBeInTheDocument();
  });

  it("puts its characters down over time, each holding its place from the start", () => {
    const clock = frames();
    const { container } = heading();
    const cells = [...container.querySelectorAll<HTMLElement>(".arrive-ch")];
    expect(cells.map((cell) => cell.textContent).join("")).toBe("Everybyte.");
    expect(cells.every((cell) => cell.dataset.s === "p")).toBe(true);

    clock.run((3.5 / ARRIVAL_RATE) * 1000);
    expect(cells.slice(0, 4).every((cell) => cell.dataset.s !== "p")).toBe(true);
    expect(cells[5].dataset.s).toBe("p");
    clock.run(5000);
    expect(cells.every((cell) => cell.dataset.s === "")).toBe(true);
    expect(clock.pending).toBe(false);
  });

  it("is plain text when nothing may move", () => {
    media.add("(prefers-reduced-motion: reduce)");
    expect(heading().container.querySelector("h2")!.innerHTML).toBe("Every byte.");
  });
});
