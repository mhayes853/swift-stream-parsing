import { useEffect, useRef } from "react";
import { onScrollSignal } from "../fx/scroll";
import { prefersReducedMotion } from "../home/useInView";
import { carried, swell, wavePath } from "./wave";

const HEIGHT = 120;

/** A line of the river between two sections. Scrolling carries it along, and it swells with how
 *  fast. */
export function Divider() {
  const ref = useRef<SVGSVGElement>(null);

  useEffect(() => {
    const svg = ref.current;
    if (!svg) return;
    const still = prefersReducedMotion();
    const lines = svg.querySelectorAll("path:not(.under)");
    const under = svg.querySelector(".under");
    let width = 0;
    const draw = ({ velocity }: { velocity: number }) => {
      const box = svg.getBoundingClientRect();
      if (width !== 0 && (box.top > window.innerHeight + 200 || box.bottom < -200)) return;
      width = box.width || 1200;
      svg.setAttribute("viewBox", `0 0 ${width} ${HEIGHT}`);
      const at = still ? 0.45 : carried(box.top, window.innerHeight);
      const height = swell(still ? 0 : velocity);
      const periods = Math.max(Math.round(width / 420), 2);
      const line = wavePath(width, HEIGHT * 0.66, height, periods, -at * 0.7);
      for (const each of lines) each.setAttribute("d", line);
      under?.setAttribute("d", wavePath(width, HEIGHT * 0.66 + 10, height * 0.8, periods, -at * 0.7 + 0.07));
    };
    const stop = onScrollSignal(draw);
    const resize = () => {
      width = 0;
      draw({ velocity: 0 });
    };
    window.addEventListener("resize", resize);
    return () => {
      stop();
      window.removeEventListener("resize", resize);
    };
  }, []);

  return (
    <svg ref={ref} className="flow-divider" aria-hidden="true" height={HEIGHT}>
      <path className="under" />
      <path className="glow" />
      <path className="glow near" />
      <path />
    </svg>
  );
}
