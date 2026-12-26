import { useLayoutEffect, useMemo } from "react";
import { prefersReducedMotion, useInView } from "../home/useInView";
import { arrivalDuration, glyphState, glyphWords } from "./glyphs";

/**
 * A run of heading text that resolves out of noise when it comes into view. The words are on the
 * page from the start and only change state, so nothing reflows as they arrive. A screen reader
 * is given the text once, whole.
 */
export function Arrive({ children: text }: { children: string }) {
  return prefersReducedMotion() ? <>{text}</> : <Arriving text={text} />;
}

function Arriving({ text }: { text: string }) {
  const [ref, inView] = useInView<HTMLSpanElement>({ once: true });
  const words = useMemo(() => glyphWords(text), [text]);

  // A layout effect: the text must be unseen before the first paint, not after it.
  useLayoutEffect(() => {
    const run = ref.current;
    if (!run) return;
    const cells = [...run.querySelectorAll<HTMLElement>(".arrive-ch")];
    const glyphs = words.flat();
    const paint = (ms: number) =>
      cells.forEach((cell, i) => {
        const next = glyphState(glyphs[i].index, ms);
        const key = next.state === "noise" ? `n${next.glyph}` : next.state === "in" ? "" : "p";
        if (cell.dataset.s === key) return;
        cell.dataset.s = key;
        if (next.state === "noise") cell.dataset.g = next.glyph;
      });
    paint(-1);
    if (!inView || typeof requestAnimationFrame === "undefined") return;
    let handle = 0;
    let origin: number | null = null;
    const tick = (now: number) => {
      origin ??= now;
      paint(now - origin);
      if (now - origin < arrivalDuration(text.length)) handle = requestAnimationFrame(tick);
    };
    handle = requestAnimationFrame(tick);
    return () => cancelAnimationFrame(handle);
  }, [ref, inView, words, text]);

  return (
    <span className="arrive">
      <span className="sr-only">{text}</span>
      <span ref={ref} className="arrive-run" aria-hidden="true">
        {words.map((word, at) => (
          <span key={at}>
            {at > 0 && " "}
            <span className="arrive-word">
              {word.map((glyph) => (
                <span key={glyph.index} className="arrive-ch">
                  {glyph.char}
                </span>
              ))}
            </span>
          </span>
        ))}
      </span>
    </span>
  );
}
