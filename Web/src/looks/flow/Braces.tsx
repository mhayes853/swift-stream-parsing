import { type Ref, useId } from "react";

// One continuous outline. A second impression behind the face gives the glass its thickness.
const outline = `M208 67 H180 Q115 67 115 131 V180 Q115 229 68 229
  V271 Q115 271 115 320 V369 Q115 433 180 433 H208 V388 H186
  Q166 388 166 366 V314 Q166 265 127 250 Q166 235 166 186 V134
  Q166 112 186 112 H208 Z`;

/** Two halves of the same glass mould, lit from opposite sides of the stream. */
export function Braces({ ref }: { ref: Ref<SVGSVGElement> }) {
  const id = useId();
  return (
    <svg ref={ref} className="flow-braces" viewBox="0 0 500 500" aria-hidden="true">
      <defs>
        <path id={id} d={outline} />
      </defs>
      {["cold", "warm"].map((side, i) => {
        const face = id + side;
        return (
          <g key={side} className={side} transform={i ? "translate(500 500) rotate(180)" : undefined}>
            <defs>
              <linearGradient id={face} x1="0" y1="0" x2=".1" y2="1">
                <stop stopColor="var(--flow-glint)" />
                <stop offset=".045" stopColor="currentColor" stopOpacity=".85" />
                <stop offset=".17" stopColor="currentColor" stopOpacity=".22" />
                <stop offset=".36" stopColor="var(--flow-glass)" stopOpacity=".65" />
                <stop offset=".49" stopColor="currentColor" stopOpacity=".84" />
                <stop offset=".56" stopColor="var(--flow-glint)" stopOpacity=".5" />
                <stop offset=".62" stopColor="currentColor" stopOpacity=".16" />
                <stop offset=".81" stopColor="var(--flow-glass)" stopOpacity=".72" />
                <stop offset=".94" stopColor="currentColor" stopOpacity=".62" />
                <stop offset=".985" stopColor="var(--flow-glint)" stopOpacity=".76" />
                <stop offset="1" stopColor="currentColor" stopOpacity=".48" />
              </linearGradient>
              <linearGradient id={face + "edge"} x2="1" y2=".1">
                <stop stopColor="var(--flow-glint)" />
                <stop offset=".27" stopColor="currentColor" />
                <stop offset=".4" stopColor="var(--flow-glint)" />
                <stop offset=".54" stopColor="currentColor" stopOpacity=".28" />
                <stop offset=".68" stopColor="var(--flow-glint)" />
                <stop offset="1" stopColor="currentColor" />
              </linearGradient>
              <radialGradient id={face + "light"} gradientUnits="userSpaceOnUse" cx="0" cy="0" r="140">
                <stop stopColor="var(--flow-glint)" stopOpacity=".8" />
                <stop offset="1" stopColor="var(--flow-glint)" stopOpacity="0" />
              </radialGradient>
            </defs>
            <g strokeLinejoin="round" stroke={`url(#${face}edge)`}>
              <use href={`#${id}`} transform="translate(15 10)" fill={`url(#${face})`} strokeWidth="2" />
              <path fill={`url(#${face}edge)`} opacity=".6" d="M208 67l15 10v45l-15-10zM208 388l15 10v45l-15-10zM68 271l15 10q26 0 34 18q-9-28-49-28" />
              <use href={`#${id}`} transform="translate(8 5)" fill="none" />
              <use href={`#${id}`} fill={`url(#${face})`} strokeWidth="3" />
              <use href={`#${id}`} fill="none" strokeWidth="10" opacity=".18" />
            </g>
            <use className="flow-reflection" href={`#${id}`} fill={`url(#${face}light)`} />
            <path fill="none" stroke="var(--flow-glint)" strokeWidth="1.6" strokeLinecap="round"
              d="M205 68H180Q116 68 116 131V158 M165 162V186Q165 235 126 250 M116 353V369Q116 432 180 432H194" />
          </g>
        );
      })}
    </svg>
  );
}
