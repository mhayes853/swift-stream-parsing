import { useEffect, useState } from "react";

export interface Player {
  index: number;
  count: number;
  playing: boolean;
  toggle: () => void;
  seek: (index: number) => void;
}

const prefersReducedMotion = () => window.matchMedia?.("(prefers-reduced-motion: reduce)").matches ?? false;

/**
 * A position in a list of `count` beats that can advance on its own. Under reduced motion "play"
 * advances one beat and stops: the reader still gets every state, without the page moving by
 * itself.
 */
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
    // Not clamped to `last` here: a seek made while the list is being swapped for a longer one is
    // in the new list's coordinates. The read above clamps.
    setRaw(Math.max(to, 0));
  };
  return { index, count, playing, toggle, seek };
}
