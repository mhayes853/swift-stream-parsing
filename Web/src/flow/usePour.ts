import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { prefersReducedMotion, useInView } from "../home/useInView";
import type { WalkthroughTrace } from "../walkthrough/types";
import { chunkOf, CLEAR_MS, ENTER_MS, FINISHED_MS, firstStop, HOLD_MS, links, nextBoundary, pour, pourRate, READ_RATE, REST_MS } from "./pour";

export interface Pour<T extends Element> {
  ref: React.RefObject<T | null>;
  arrived: number;
  entering: number | null;
  moving: boolean;
  clearing: boolean;
  still: boolean;
  goTo(bytes: number): void;
}

export function usePour<T extends Element>(trace: WalkthroughTrace): Pour<T> {
  const [ref, inView] = useInView<T>();
  const still = prefersReducedMotion();
  const total = trace.bytes.length;
  // State tracks whole bytes so React only re-renders when a byte lands, not every rAF.
  const [bytes, seek] = useState(still ? total : 0);
  const [target, setTarget] = useState<number | null>(null);
  const [entering, setEntering] = useState<number | null>(null);
  const [clearing, setClearing] = useState(false);
  const at = useRef(bytes);
  at.current = bytes;
  const changes = useMemo(() => links(trace), [trace]);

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
        // Pause at value changes during normal reading; multi-chunk jumps run straight through.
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
    const chunk = chunkOf(trace, from);
    const fresh = from === trace.chunks[chunk].offset;
    if (fresh) setEntering(chunk);
    const timer = window.setTimeout(() => (handle = requestAnimationFrame(tick)), fresh ? ENTER_MS : 0);
    return () => {
      window.clearTimeout(timer);
      cancelAnimationFrame(handle);
    };
  }, [target, trace, changes, still]);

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
