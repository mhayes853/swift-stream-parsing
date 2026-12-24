import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { useFeed } from "../../home/useFeed";
import { useInView } from "../../home/useInView";
import type { WalkthroughTrace } from "../../walkthrough/types";
import { chunkOf, ENTER_MS, firstStop, HOLD_MS, links, nextBoundary, pour, pourRate, READ_RATE, REST_MS } from "./pour";

export interface Pour<T extends Element> {
  /** Goes on the demo's root: the pass starts when it scrolls into view. */
  ref: React.RefObject<T | null>;
  /** Whole bytes in. Everything drawn is read at this count. */
  arrived: number;
  /** The chunk on its way in, before its first byte counts. */
  entering: number | null;
  /** A chunk is coming in or being read. */
  moving: boolean;
  /** The pass is sending chunks by itself. */
  running: boolean;
  still: boolean;
  /** Sends one more chunk, and no more. The pass stops running by itself. */
  send(): void;
  /** Runs on, or empties back, to a byte count. */
  goTo(bytes: number): void;
  play(): void;
  replay(): void;
}

/**
 * The shared transport, a chunk at a time: a packet comes in, is read through at a pace the eye
 * can follow, and the pass rests. By itself it does that until the document is in; a press does
 * it once.
 */
export function usePour<T extends Element>(trace: WalkthroughTrace): Pour<T> {
  // The shared count, moved only from here: its own pass is not used.
  const { bytes, still, seek } = useFeed<Element>(trace, { rate: READ_RATE, pauseMs: 0 }, false);
  const [ref, inView] = useInView<T>();
  const total = trace.bytes.length;
  const [auto, setAuto] = useState(!still);
  // Where the run in hand ends. None at rest.
  const [target, setTarget] = useState<number | null>(null);
  const [entering, setEntering] = useState<number | null>(null);
  const at = useRef(bytes);
  at.current = bytes;
  // Chunks pressed for while one is still being read.
  const queued = useRef(0);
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
        seek(reached);
      }
      if (reached < target) {
        handle = requestAnimationFrame(tick);
      } else if (queued.current > 0 && target < total) {
        queued.current -= 1;
        at.current = target;
        setTarget(nextBoundary(trace, target));
      } else {
        queued.current = 0;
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
  }, [target, seek, trace, total, changes, still]);

  // By itself: the next chunk, after a rest, until the document is in.
  useEffect(() => {
    if (!auto || !inView || target !== null) return;
    if (at.current >= total) {
      setAuto(false);
      return;
    }
    const timer = window.setTimeout(() => setTarget(nextBoundary(trace, at.current)), at.current === 0 ? 240 : REST_MS);
    return () => window.clearTimeout(timer);
  }, [auto, inView, target, total, trace]);

  const goTo = useCallback(
    (to: number) => {
      setAuto(false);
      setEntering(null);
      queued.current = 0;
      if (still || to <= at.current) {
        setTarget(null);
        seek(to);
      } else {
        setTarget(to);
      }
    },
    [seek, still]
  );
  const send = useCallback(() => {
    setAuto(false);
    // Pressed again while a chunk is still being read, it queues the one after.
    if (target !== null) {
      queued.current += 1;
      return;
    }
    // Finished: the press empties the document and sends the first chunk again.
    if (at.current >= total) {
      seek(0);
      at.current = 0;
    }
    setTarget(nextBoundary(trace, at.current));
  }, [seek, target, total, trace]);
  const replay = useCallback(() => {
    if (still) return;
    queued.current = 0;
    setTarget(null);
    setEntering(null);
    seek(0);
    at.current = 0;
    setAuto(true);
  }, [seek, still]);
  const play = useCallback(() => {
    if (still) return;
    if (at.current >= total) return replay();
    setAuto(true);
  }, [replay, still, total]);

  return { ref, arrived: Math.floor(bytes), entering, moving: target !== null, running: auto, still, send, goTo, play, replay };
}
