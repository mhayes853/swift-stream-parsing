import { useLayoutEffect, useMemo, useRef } from "react";
import { prefersReducedMotion, useInView } from "../home/useInView";
import { type Arrival, lookOf } from "../lib/look";
import { arrivalDuration, glyphState, glyphWords } from "./glyphs";
import { useLookId } from "./look";
import { receive, useStream } from "./stream";

/**
 * A run of heading text that arrives the way the look says: put down a character at a time, or
 * resolved out of noise. The words are on the page from the start and only change state, so
 * nothing reflows as they arrive. A screen reader is given the text once, whole.
 */
export function Arrive({ children: text, only }: { children: string; /** Arrives only in looks that put text down this way; plain in the rest. */ only?: Arrival }) {
  const look = lookOf(useLookId());
  const still = prefersReducedMotion();
  if (look.arrival === "plain" || (only && look.arrival !== only) || (still && !look.lens)) return <>{text}</>;
  return <Arriving text={text} mode={still ? "plain" : look.arrival} rate={look.rate} lens={look.lens && !only} />;
}

function Arriving({ text, mode, rate: own, lens }: { text: string; mode: Arrival; rate: number; lens: boolean }) {
  const [ref, inView] = useInView<HTMLSpanElement>({ once: true });
  const { rate: chosen, epoch } = useStream();
  const rate = chosen ?? own;
  const words = useMemo(() => glyphWords(text), [text]);
  const pace = useRef(rate);
  pace.current = rate;

  // A layout effect: the text must be unseen before the first paint, not after it.
  useLayoutEffect(() => {
    const run = ref.current;
    if (!run || mode === "plain") return;
    const cells = [...run.querySelectorAll<HTMLElement>(".arrive-ch")];
    const glyphs = words.flat();
    const paint = (ms: number) => {
      let counted = 0;
      cells.forEach((cell, i) => {
        const glyph = glyphs[i];
        const next = glyphState(mode, glyph.index, ms, pace.current);
        const key = next.state === "noise" ? `n${next.glyph}` : next.state === "in" ? (next.caret ? "c" : "") : "p";
        if (cell.dataset.s === key) return;
        if (next.state === "in" && cell.dataset.s !== "" && cell.dataset.s !== "c") counted += glyph.bytes;
        cell.dataset.s = key;
        if (next.state === "noise") cell.dataset.g = next.glyph;
      });
      receive(counted);
    };
    paint(-1);
    if (!inView || typeof requestAnimationFrame === "undefined") return;
    let handle = 0;
    let origin: number | null = null;
    const tick = (now: number) => {
      origin ??= now;
      const ms = now - origin;
      paint(ms);
      // The last character's caret is the only thing left after this; one more frame clears it.
      if (ms < arrivalDuration(mode, text.length + 1, pace.current) + 400) handle = requestAnimationFrame(tick);
      else paint(Number.POSITIVE_INFINITY);
    };
    handle = requestAnimationFrame(tick);
    return () => cancelAnimationFrame(handle);
  }, [ref, inView, mode, words, text, epoch]);

  // The lens: letters near the pointer give way to the byte that encodes them.
  const move = (event: React.PointerEvent<HTMLSpanElement>) => {
    const size = parseFloat(getComputedStyle(event.currentTarget).fontSize);
    const reach = Math.max(28, size * 0.62);
    for (const cell of event.currentTarget.querySelectorAll<HTMLElement>(".arrive-ch")) {
      const box = cell.getBoundingClientRect();
      const near = Math.abs(box.left + box.width / 2 - event.clientX) < reach && Math.abs(box.top + box.height / 2 - event.clientY) < Math.max(reach, box.height * 0.6);
      cell.toggleAttribute("data-lens", near);
    }
  };
  const leave = (event: React.PointerEvent<HTMLSpanElement>) => {
    for (const cell of event.currentTarget.querySelectorAll(".arrive-ch[data-lens]")) cell.removeAttribute("data-lens");
  };

  return (
    <span className="arrive">
      <span className="sr-only">{text}</span>
      <span ref={ref} className="arrive-run" aria-hidden="true" onPointerMove={lens ? move : undefined} onPointerLeave={lens ? leave : undefined}>
        {words.map((word, at) => (
          <span key={at}>
            {at > 0 && " "}
            <span className="arrive-word">
              {word.map((glyph) => (
                <span key={glyph.index} className="arrive-ch" data-hex={glyph.hex}>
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
