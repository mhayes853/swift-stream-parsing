import { useEffect, useRef } from "react";
import benchmarks from "../../../content/benchmarks.json";
import { onScrollSignal } from "../../fx/scroll";
import { prefersReducedMotion, useInView } from "../../home/useInView";
import type { Benchmarks } from "../../lib/throughput";
import { tickerItems, tickerStep } from "./wire";

const data = benchmarks as Benchmarks;
const items = tickerItems(data);

/**
 * A ticker between two sections: the name of the one it opens, then every figure from the
 * throughput chart running past. It runs faster while the page is scrolled, and backwards while
 * it is scrolled up.
 */
export function Ticker({ label }: { label: string }) {
  const [ref, inView] = useInView<HTMLDivElement>();
  const run = useRef<HTMLDivElement>(null);

  useEffect(() => {
    const element = run.current;
    if (!element || !inView || prefersReducedMotion() || typeof requestAnimationFrame === "undefined") return;
    let velocity = 0;
    const stop = onScrollSignal((signal) => (velocity = signal.velocity));
    let offset = 0;
    let before: number | null = null;
    let handle = requestAnimationFrame(function tick(now: number) {
      // Two copies side by side: one copy's width is half the run's.
      offset = tickerStep(offset, before === null ? 0 : Math.min(now - before, 100), velocity, element.scrollWidth / 2);
      before = now;
      element.style.transform = `translate3d(${-offset.toFixed(1)}px, 0, 0)`;
      handle = requestAnimationFrame(tick);
    });
    return () => {
      cancelAnimationFrame(handle);
      stop();
    };
  }, [inView]);

  return (
    <div ref={ref} className="wire-ticker" aria-hidden="true">
      <b className="wire-ticker-label">{label}</b>
      <div className="wire-ticker-window">
        <div ref={run} className="wire-ticker-run">
          {[0, 1].map((copy) => (
            <span key={copy}>
              {items.map((item) => (
                <span key={`${item.name}-${item.tag}`} className="wire-ticker-item">
                  {item.name} <i>{item.tag}</i> <b>{item.value}</b> {data.unit}
                </span>
              ))}
            </span>
          ))}
        </div>
      </div>
    </div>
  );
}
