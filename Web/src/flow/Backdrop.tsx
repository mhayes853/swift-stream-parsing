import { useId } from "react";

/** Two tile sizes keep the glints and the finer points from repeating together. */
export function Backdrop() {
  const id = useId();
  return (
    <svg className="flow-backdrop" aria-hidden="true" focusable="false">
      <defs>
        <pattern id={`${id}-dust`} width="379" height="311" patternUnits="userSpaceOnUse" patternTransform="rotate(-13)">
          <g fill="none" stroke="var(--flow-glyph)" strokeLinecap="round">
            <path opacity=".32" strokeWidth="1.4" d="M33 24h0 M135 93h0 M181 51h0 M257 17h0 M318 125h0
              M22 158h0 M89 243h0 M129 229h0 M170 169h0 M234 254h0 M277 195h0 M364 275h0 M193 283h0" />
            <path opacity=".55" strokeWidth="2" d="M89 115h0 M261 84h0 M329 43h0 M46 276h0 M216 201h0 M340 219h0" />
          </g>
        </pattern>
        <radialGradient id={`${id}-halo`}>
          <stop stopColor="var(--flow-quick)" stopOpacity=".4" />
          <stop offset=".45" stopColor="var(--flow-quick)" stopOpacity=".1" />
          <stop offset="1" stopColor="var(--flow-quick)" stopOpacity="0" />
        </radialGradient>
        <pattern id={`${id}-glints`} width="683" height="517" patternUnits="userSpaceOnUse" patternTransform="rotate(17)">
          <g fill={`url(#${id}-halo)`}>
            <circle cx="89" cy="92" r="16" />
            <circle cx="518" cy="395" r="8" />
          </g>
          <path fill="var(--flow-glyph)" transform="translate(89 92) rotate(-17)" d="M0-6Q.6-.5 5 0Q.6.5 0 6Q-.6.5-5 0Q-.6-.5 0-6" />
          <circle fill="var(--flow-glyph)" cx="518" cy="395" r="1.4" />
          <g fill="var(--flow-warm)">
            <circle cx="117" cy="433" r="1.3" />
            <circle cx="452" cy="98" r="1" />
            <circle cx="626" cy="143" r="1.5" />
          </g>
        </pattern>
      </defs>
      <rect width="100%" height="100%" fill={`url(#${id}-dust)`} />
      <rect width="100%" height="100%" fill={`url(#${id}-glints)`} />
    </svg>
  );
}
