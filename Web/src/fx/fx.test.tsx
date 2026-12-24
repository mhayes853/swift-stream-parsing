import { act, render, screen } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { LOOKS } from "../lib/look";
import { frames } from "../test/frames";
import { media } from "../test/setup";
import { Arrive } from "./Arrive";
import { NOISE_MS, arrivalDuration, glyphState, glyphWords } from "./arrive";
import { LookContext } from "./look";
import { easeVelocity } from "./scroll";
import { onReceived, receive, resendStream, setStreamRate } from "./stream";

describe("glyphWords", () => {
  it("splits text into words of characters, counting the spaces between them", () => {
    const words = glyphWords("it’s in");
    expect(words.map((word) => word.map((glyph) => glyph.char).join(""))).toEqual(["it’s", "in"]);
    expect(words[1][0].index).toBe(5);
  });

  it("gives each character the first byte that encodes it, and how many do", () => {
    const [[a, , quote]] = glyphWords("it’s");
    expect(a).toMatchObject({ hex: "69", bytes: 1 });
    expect(quote).toMatchObject({ char: "’", hex: "E2", bytes: 3 });
  });
});

describe("glyphState", () => {
  it("shows everything at once when text does not arrive", () => {
    expect(glyphState("plain", 40, 0, 10)).toEqual({ state: "in", caret: false });
    expect(arrivalDuration("plain", 40, 10)).toBe(0);
  });

  it("puts typed characters down one after another, with the caret on the newest", () => {
    // Ten a second: the fourth character lands at 300 ms.
    expect(glyphState("type", 3, 299, 10)).toEqual({ state: "pending" });
    expect(glyphState("type", 3, 300, 10)).toEqual({ state: "in", caret: true });
    expect(glyphState("type", 3, 400, 10)).toEqual({ state: "in", caret: false });
    expect(arrivalDuration("type", 12, 10)).toBe(1200);
  });

  it("runs noise through a place just before the character that lands there", () => {
    expect(glyphState("decode", 3, 299, 10)).toEqual({ state: "pending" });
    const noise = glyphState("decode", 3, 300, 10);
    expect(noise.state).toBe("noise");
    expect(glyphState("decode", 3, 300 + NOISE_MS, 10)).toEqual({ state: "in", caret: false });
    expect(arrivalDuration("decode", 12, 10)).toBe(1200 + NOISE_MS);
    // The noise changes while it shows.
    const glyphs = new Set<string>();
    for (let ms = 300; ms < 300 + NOISE_MS; ms += 10) {
      const state = glyphState("decode", 3, ms, 10);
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

describe("the stream", () => {
  it("counts what has arrived and starts over when the page is resent", () => {
    const seen: number[] = [];
    resendStream();
    const stop = onReceived((bytes) => seen.push(bytes));
    receive(3);
    receive(0);
    receive(4);
    resendStream();
    receive(1);
    stop();
    receive(100);
    expect(seen).toEqual([0, 3, 7, 1]);
    setStreamRate(null);
  });
});

describe("Arrive", () => {
  const typed = LOOKS.find((look) => look.arrival === "type")!;
  const plain = LOOKS.find((look) => look.arrival === "plain")!;
  const heading = (look: (typeof LOOKS)[number]["id"], only?: "type") =>
    render(
      <LookContext.Provider value={look}>
        <h2>
          <Arrive only={only}>Every byte.</Arrive>
        </h2>
      </LookContext.Provider>
    );

  it("is plain text in a look whose text does not arrive", () => {
    const { container } = heading(plain.id);
    expect(container.querySelector("h2")!.innerHTML).toBe("Every byte.");
  });

  it("is read once by a screen reader, however it is drawn", () => {
    heading(typed.id);
    expect(screen.getByRole("heading", { name: "Every byte." })).toBeInTheDocument();
  });

  it("puts its characters down over time, each holding its place from the start", () => {
    const clock = frames();
    const { container } = heading(typed.id);
    const cells = [...container.querySelectorAll<HTMLElement>(".arrive-ch")];
    expect(cells.map((cell) => cell.textContent).join("")).toBe("Everybyte.");
    expect(cells.every((cell) => cell.dataset.s === "p")).toBe(true);
    expect(cells[0].dataset.hex).toBe("45");

    clock.run((3.5 / typed.rate) * 1000);
    expect(cells.slice(0, 4).every((cell) => cell.dataset.s !== "p")).toBe(true);
    expect(cells[5].dataset.s).toBe("p");
    clock.run(5000);
    expect(cells.every((cell) => cell.dataset.s === "")).toBe(true);
    expect(clock.pending).toBe(false);

    // Sent again, it starts from nothing.
    act(() => resendStream());
    expect(cells.every((cell) => cell.dataset.s === "p")).toBe(true);
  });

  it("arrives only where text is put down that way, when asked to", () => {
    const decoded = LOOKS.find((look) => look.arrival === "decode")!;
    expect(heading(decoded.id, "type").container.querySelector(".arrive-ch")).toBeNull();
    expect(heading(typed.id, "type").container.querySelector(".arrive-ch")).not.toBeNull();
  });

  it("does not move when nothing may, and still shows bytes under the pointer where the look does", () => {
    media.add("(prefers-reduced-motion: reduce)");
    const { container } = heading(typed.id);
    const cells = [...container.querySelectorAll<HTMLElement>(".arrive-ch")];
    expect(typed.lens).toBe(true);
    expect(cells.length).toBeGreaterThan(0);
    expect(cells.every((cell) => cell.dataset.s === undefined)).toBe(true);
  });
});
