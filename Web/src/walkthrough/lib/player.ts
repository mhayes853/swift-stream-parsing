import { useEffect, useState } from "react";

export interface Player {
  index: number;
  count: number;
  playing: boolean;
  toggle: () => void;
  seek: (index: number) => void;
}

const prefersReducedMotion = () => window.matchMedia?.("(prefers-reduced-motion: reduce)").matches ?? false;

// Under reduced motion, "play" advances one beat at a time instead of running a timer.
export function usePlayer(count: number, intervalMs: number, initial = 0): Player {
  const [raw, setRaw] = useState(initial);
  const [playing, setPlaying] = useState(false);
  const last = Math.max(count - 1, 0);
  const index = Math.min(raw, last);

  useEffect(() => {
    if (!playing) return;
    if (index >= last) {
      setPlaying(false);
      return;
    }
    const timer = window.setTimeout(() => setRaw(index + 1), intervalMs);
    return () => window.clearTimeout(timer);
  }, [playing, index, last, intervalMs]);

  const toggle = () => {
    if (prefersReducedMotion()) {
      setRaw(index >= last ? 0 : index + 1);
      return;
    }
    if (!playing && index >= last) setRaw(0);
    setPlaying(!playing);
  };
  const seek = (to: number) => {
    setPlaying(false);
    // Unclamped on write so seeks during a mode switch preserve new-list indices; clamped on read.
    setRaw(Math.max(to, 0));
  };
  return { index, count, playing, toggle, seek };
}
