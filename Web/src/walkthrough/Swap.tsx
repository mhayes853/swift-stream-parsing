import { useEffect, useLayoutEffect, useRef, useState } from "react";
import type { CSSProperties, ReactNode } from "react";
import { cx } from "../lib/cx";
import type { Direction } from "./lib/swap";

const prefersReducedMotion = () => window.matchMedia?.("(prefers-reduced-motion: reduce)").matches ?? false;

interface Leaving {
  id: string;
  node: ReactNode;
}

// Replaces content only when `id` changes; same-`id` updates animate in place.
export function Swap({
  id,
  direction,
  ms,
  className,
  live,
  children
}: {
  id: string;
  direction: Direction;
  ms: number;
  className?: string;
  // Keeps `aria-live` on the persistent outer slot so announcements fire on swap.
  live?: boolean;
  children: ReactNode;
}) {
  const [shown, setShown] = useState(id);
  const [leaving, setLeaving] = useState<Leaving | null>(null);
  const [moving, setMoving] = useState<Direction>(direction);
  // Previous render's children, used as the outgoing copy when `id` changes.
  const drawn = useRef<ReactNode>(children);
  if (shown !== id) {
    setShown(id);
    setMoving(direction);
    setLeaving(ms > 0 && !prefersReducedMotion() ? { id: shown, node: drawn.current } : null);
  }
  useLayoutEffect(() => {
    drawn.current = children;
  });

  useEffect(() => {
    if (leaving === null) return;
    const timer = window.setTimeout(() => setLeaving(null), ms);
    return () => window.clearTimeout(timer);
  }, [leaving, ms]);

  // Track explicit height so CSS transitions smoothly between slots of different heights.
  const current = useRef<HTMLDivElement>(null);
  const [height, setHeight] = useState<number | null>(null);
  useLayoutEffect(() => {
    const element = current.current;
    if (element === null || typeof ResizeObserver === "undefined") return;
    const measure = () => setHeight(element.offsetHeight);
    measure();
    const observer = new ResizeObserver(measure);
    observer.observe(element);
    return () => observer.disconnect();
  }, [shown]);

  const style = { "--wt-way": moving, height: height ?? undefined } as CSSProperties;
  return (
    <div className={cx("wt-swap", className)} style={style} aria-live={live ? "polite" : undefined}>
      {[
        leaving && (
          <div key={leaving.id} className="wt-swap-item out" aria-hidden="true" inert>
            {leaving.node}
          </div>
        ),
        <div key={shown} ref={current} className={cx("wt-swap-item", leaving !== null && "in")}>
          {shown === id ? children : drawn.current}
        </div>
      ]}
    </div>
  );
}
