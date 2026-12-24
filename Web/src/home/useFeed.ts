import { useCallback, useEffect, useRef, useState } from "react";
import { advance, type DemoFrame, type Pace, START, type Transport, frameAt } from "./demo";
import { prefersReducedMotion, useInView } from "./useInView";
import type { WalkthroughTrace } from "../walkthrough/types";

export interface Feed<T extends Element> {
  /** Goes on the demo's root: the pass starts when it scrolls into view. */
  ref: React.RefObject<T | null>;
  /** Bytes in, with the fraction of the next one. */
  bytes: number;
  frame: DemoFrame;
  /** The pass is running by itself. */
  running: boolean;
  /** Nothing may move: the demo opens finished and a pass jumps to its end. */
  still: boolean;
  play(): void;
  pause(): void;
  /** Puts the count where the reader asks. The pass stops: the reader is feeding it now. */
  seek(bytes: number): void;
  /** Starts a pass from the first byte. */
  replay(): void;
}

/**
 * The hero demo's transport, shared by every look: how many bytes of the recording are in, a
 * pass that runs by itself once the demo is in view, and the reader's hands on it.
 */
export function useFeed<T extends Element>(trace: WalkthroughTrace, pace: Pace, autoplay = true): Feed<T> {
  const [ref, inView] = useInView<T>();
  const still = prefersReducedMotion();
  const total = trace.bytes.length;
  const [transport, setTransport] = useState<Transport>(() => (still ? { bytes: total, wait: 0 } : START));
  const [running, setRunning] = useState(autoplay && !still);
  // Read by the frame loop, so a change of pace applies without restarting it.
  const current = useRef(pace);
  current.current = pace;

  useEffect(() => {
    if (!running || !inView || typeof requestAnimationFrame === "undefined") return;
    let handle = 0;
    let before: number | null = null;
    const tick = (now: number) => {
      // A background tab hands back one long frame; it is not a second of bytes.
      const elapsed = before === null ? 0 : Math.min(now - before, 100);
      before = now;
      setTransport((from) => (elapsed === 0 ? from : advance(trace, from, elapsed, current.current)));
      handle = requestAnimationFrame(tick);
    };
    handle = requestAnimationFrame(tick);
    return () => cancelAnimationFrame(handle);
  }, [trace, running, inView]);

  // One pass: once the document is complete nothing further is scheduled.
  const done = transport.bytes >= total;
  useEffect(() => {
    if (done) setRunning(false);
  }, [done]);

  const seek = useCallback(
    (bytes: number) => {
      setRunning(false);
      setTransport({ bytes: Math.min(Math.max(bytes, 0), total), wait: 0 });
    },
    [total]
  );
  const replay = useCallback(() => {
    if (still) return;
    setTransport(START);
    setRunning(true);
  }, [still]);
  const play = useCallback(() => {
    if (still) return setTransport({ bytes: total, wait: 0 });
    setTransport((from) => (from.bytes >= total ? START : from));
    setRunning(true);
  }, [still, total]);
  const pause = useCallback(() => setRunning(false), []);

  return { ref, bytes: transport.bytes, frame: frameAt(trace, transport.bytes), running: running && !done, still, play, pause, seek, replay };
}
