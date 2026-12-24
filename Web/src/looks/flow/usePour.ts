import { useCallback, useEffect, useRef, useState } from "react";
import { type Feed, useFeed } from "../../home/useFeed";
import type { WalkthroughTrace } from "../../walkthrough/types";
import { FLOW_PACE, type Sent, landedBy, nextBoundary, pour, pourRate, trimLog } from "./pour";

export interface Pour<T extends Element> extends Feed<T> {
  /** Whole bytes sent: on their way, or in. */
  sent: number;
  /** Whole bytes in. The value is read at this count. */
  landed: number;
  /** Sends one more chunk, and no more. The pass stops running by itself. */
  send(): void;
  /** Runs on, or empties back, to a byte count. */
  goTo(bytes: number): void;
}

/** The shared transport with the reader's hand on it, and the time a byte spends in the air. */
export function usePour<T extends Element>(trace: WalkthroughTrace): Pour<T> {
  const feed = useFeed<T>(trace, FLOW_PACE);
  const { bytes, still, seek, pause } = feed;
  const total = trace.bytes.length;
  // Where the run the reader asked for ends. None while nobody has, or once it is there.
  const [target, setTarget] = useState<number | null>(null);
  const at = useRef(bytes);
  at.current = bytes;
  const landed = useLanded(Math.floor(bytes), still);

  useEffect(() => {
    if (target === null || typeof requestAnimationFrame === "undefined") return;
    const rate = pourRate(at.current, target);
    let reached = at.current;
    let before: number | null = null;
    let handle = 0;
    const tick = (now: number) => {
      reached = pour(reached, target, before === null ? 0 : Math.min(now - before, 100), rate);
      before = now;
      seek(reached);
      if (reached < target) handle = requestAnimationFrame(tick);
      else setTarget(null);
    };
    handle = requestAnimationFrame(tick);
    return () => cancelAnimationFrame(handle);
  }, [target, seek]);

  const goTo = useCallback(
    (to: number) => {
      pause();
      if (still || to <= at.current) {
        setTarget(null);
        seek(to);
      } else {
        setTarget(to);
      }
    },
    [pause, seek, still]
  );
  const send = useCallback(() => {
    // Finished: the press empties the document and sends the first chunk again.
    if (at.current >= total) {
      seek(0);
      at.current = 0;
    }
    // Pressed again while a chunk is still running in, it queues the one after.
    goTo(nextBoundary(trace, target ?? at.current));
  }, [goTo, seek, target, total, trace]);

  return {
    ...feed,
    sent: Math.floor(bytes),
    landed,
    send,
    goTo,
    play: () => {
      setTarget(null);
      feed.play();
    },
    replay: () => {
      setTarget(null);
      feed.replay();
    }
  };
}

/** The count a flight behind `sent`. Going back lands at once: there is nothing to fly. */
function useLanded(sent: number, still: boolean): number {
  const [landed, setLanded] = useState(sent);
  const latest = useRef(sent);
  const log = useRef<Sent[]>([{ time: Number.NEGATIVE_INFINITY, bytes: sent }]);
  const handle = useRef(0);

  useEffect(() => {
    const back = sent < latest.current;
    latest.current = sent;
    if (still || back || typeof requestAnimationFrame === "undefined") {
      cancel(handle.current);
      handle.current = 0;
      log.current = [{ time: Number.NEGATIVE_INFINITY, bytes: sent }];
      setLanded(sent);
      return;
    }
    if (handle.current !== 0 || sent === log.current[log.current.length - 1].bytes) return;
    const tick = (now: number) => {
      if (latest.current > log.current[log.current.length - 1].bytes) log.current.push({ time: now, bytes: latest.current });
      log.current = trimLog(log.current, now);
      const down = landedBy(log.current, now);
      setLanded(down);
      handle.current = down < latest.current ? requestAnimationFrame(tick) : 0;
    };
    handle.current = requestAnimationFrame(tick);
  }, [sent, still]);

  useEffect(
    () => () => {
      cancel(handle.current);
      handle.current = 0;
    },
    []
  );
  return landed;
}

const cancel = (handle: number) => {
  if (handle !== 0) cancelAnimationFrame(handle);
};
