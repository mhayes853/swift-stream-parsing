import { useEffect, useId, useRef } from "react";
import { onScrollSignal } from "../../fx/scroll";
import { prefersReducedMotion } from "../../home/useInView";
import { carried, spelled, swell, wavePath } from "./wave";

const HEIGHT = 120;

/** A line of the river between two sections, carrying the next one's name, after the bytes that
 *  spell it. Scrolling carries it along, and the line swells with how fast. */
export function Divider({ label }: { label: string }) {
  const id = useId();
  const ref = useRef<SVGSVGElement>(null);

  useEffect(() => {
    const svg = ref.current;
    if (!svg) return;
    const still = prefersReducedMotion();
    const [line, under] = svg.querySelectorAll("path");
    const text = svg.querySelector("textPath");
    let width = 0;
    const draw = ({ velocity }: { velocity: number }) => {
      const box = svg.getBoundingClientRect();
      if (width !== 0 && (box.top > window.innerHeight + 200 || box.bottom < -200)) return;
      width = box.width || 1200;
      svg.setAttribute("viewBox", `0 0 ${width} ${HEIGHT}`);
      const at = still ? 0.45 : carried(box.top, window.innerHeight);
      const height = swell(still ? 0 : velocity);
      const periods = Math.max(Math.round(width / 420), 2);
      line.setAttribute("d", wavePath(width, HEIGHT * 0.66, height, periods, -at * 0.7));
      under.setAttribute("d", wavePath(width, HEIGHT * 0.66 + 10, height * 0.8, periods, -at * 0.7 + 0.07));
      text?.setAttribute("startOffset", `${(4 + at * 48).toFixed(2)}%`);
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
      <path id={id} />
      <path className="under" />
      <text dy="-10">
        <textPath href={`#${id}`}>
          <tspan className="flow-bytes">{spelled(label)}</tspan>
          <tspan dx="18">{label}</tspan>
        </textPath>
      </text>
    </svg>
  );
}
