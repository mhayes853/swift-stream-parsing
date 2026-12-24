import { useEffect, useLayoutEffect, useRef, useState } from "react";
import type { CSSProperties, ReactNode } from "react";
import { cx } from "../lib/cx";
import type { Direction } from "./lib/swap";

const prefersReducedMotion = () => window.matchMedia?.("(prefers-reduced-motion: reduce)").matches ?? false;

interface Leaving {
  id: string;
  node: ReactNode;
}

/**
 * One slot whose content is replaced. When `id` changes, what was there stays for `ms` and leaves
 * the way the walkthrough is moving while the new content comes in after it, and the slot's
 * height runs from the old content's to the new. With `ms` at zero, or under reduced motion, the
 * content is replaced at once.
 *
 * Content that changes under the same `id` is updated in place: a scene stepping through its
 * frames is one drawing, not a row of them.
 */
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
  /** Announce the new content to a screen reader. The slot is the live region, so it is not
   *  replaced along with what it holds. */
  live?: boolean;
  children: ReactNode;
}) {
  const [shown, setShown] = useState(id);
  const [leaving, setLeaving] = useState<Leaving | null>(null);
  const [moving, setMoving] = useState<Direction>(direction);
  // What was drawn last, which is what has to leave: the children this render was handed belong
  // to the new id.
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

  // The slot takes the height of what it holds now, so the change between two heights is a
  // transition and whatever is below it is carried rather than dropped.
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
