import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { prefersReducedMotion, useInView } from "../home/useInView";
import type { WalkthroughTrace } from "../walkthrough/types";
import { chunkOf, CLEAR_MS, ENTER_MS, FINISHED_MS, firstStop, HOLD_MS, links, nextBoundary, pour, pourRate, READ_RATE, REST_MS } from "./pour";

export interface Pour<T extends Element> {
  /** Goes on the demo's root: the passes run while it is in view. */
  ref: React.RefObject<T | null>;
  /** Whole bytes in. Everything drawn is read at this count. */
  arrived: number;
  /** The chunk on its way in, before its first byte counts. */
  entering: number | null;
  /** A chunk is coming in or being read. */
  moving: boolean;
  /** The finished document is fading out, before the next pass starts. */
  clearing: boolean;
  still: boolean;
  /** Runs on, or empties back, to a byte count. The pass goes on from there. */
  goTo(bytes: number): void;
}

/**
 * The demo's transport, a chunk at a time: a packet comes in, is read through at a pace the eye
 * can follow, and the pass rests. Once the document is in it stays for a while, clears, and the
 * next pass starts. Where nothing may move, it opens finished and only a press changes it.
 */
export function usePour<T extends Element>(trace: WalkthroughTrace): Pour<T> {
  const [ref, inView] = useInView<T>();
  const still = prefersReducedMotion();
  const total = trace.bytes.length;
  // Whole bytes only. The part of the next one is the run's to keep, so the page is drawn again
  // when a byte lands and not on every frame.
  const [bytes, seek] = useState(still ? total : 0);
  // Where the run in hand ends. None at rest.
  const [target, setTarget] = useState<number | null>(null);
  const [entering, setEntering] = useState<number | null>(null);
  const [clearing, setClearing] = useState(false);
  const at = useRef(bytes);
  at.current = bytes;
  const changes = useMemo(() => links(trace), [trace]);

  // One run: the packet comes in, then is read to the target.
  useEffect(() => {
    if (target === null) return;
    const from = at.current;
    if (still || typeof requestAnimationFrame === "undefined") {
      seek(target);
      setTarget(null);
      return;
    }
    const rate = pourRate(from, target);
    let reached = from;
    let before: number | null = null;
    let held = 0;
    let handle = 0;
    const tick = (now: number) => {
      const ms = before === null ? 0 : Math.min(now - before, 100);
      before = now;
      if (held > 0) {
        held -= ms;
      } else {
        const next = pour(reached, target, ms, rate);
        // At reading speed the count stops where the value changes, for as long as the change
        // takes to reach its field. A jump over several chunks runs straight through.
        const stop = rate === READ_RATE ? firstStop(changes, reached, next) : null;
        reached = stop ?? next;
        if (stop !== null && stop < target) held = HOLD_MS;
        seek(Math.floor(reached));
      }
      if (reached < target) {
        handle = requestAnimationFrame(tick);
      } else {
        setEntering(null);
        setTarget(null);
      }
    };
    // A packet only comes in from a chunk's start; a run resumed part-way reads on at once.
    const chunk = chunkOf(trace, from);
    const fresh = from === trace.chunks[chunk].offset;
    if (fresh) setEntering(chunk);
    const timer = window.setTimeout(() => (handle = requestAnimationFrame(tick)), fresh ? ENTER_MS : 0);
    return () => {
      window.clearTimeout(timer);
      cancelAnimationFrame(handle);
    };
  }, [target, trace, changes, still]);

  // By itself: the next chunk after a rest, or, with the document in, the next pass.
  useEffect(() => {
    if (still || !inView || target !== null) return;
    const [wait, next] = clearing
      ? [CLEAR_MS, () => (seek(0), setClearing(false))]
      : bytes >= total
        ? [FINISHED_MS, () => setClearing(true)]
        : [bytes === 0 ? 240 : REST_MS, () => setTarget(nextBoundary(trace, bytes))];
    const timer = window.setTimeout(next, wait);
    return () => window.clearTimeout(timer);
  }, [still, inView, target, clearing, bytes, total, trace]);

  const goTo = useCallback(
    (to: number) => {
      setEntering(null);
      setClearing(false);
      if (still || to <= at.current) {
        setTarget(null);
        seek(to);
      } else {
        setTarget(to);
      }
    },
    [still]
  );

  return { ref, arrived: bytes, entering, moving: target !== null, clearing, still, goTo };
}
