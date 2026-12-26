import type { ReactNode } from "react";

// The transport's icons, drawn rather than typed: a glyph's size and weight change with the font.

function Icon({ children }: { children: ReactNode }) {
  return (
    <svg className="wt-icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false">
      {children}
    </svg>
  );
}

const line = { fill: "none", stroke: "currentColor", strokeWidth: 2.6, strokeLinecap: "round", strokeLinejoin: "round" } as const;

export const PlayIcon = () => <Icon><path fill="currentColor" d="M7 4.6v14.8a1 1 0 0 0 1.5.86l12.2-7.4a1 1 0 0 0 0-1.72L8.5 3.74A1 1 0 0 0 7 4.6Z" /></Icon>;
export const PauseIcon = () => <Icon><path fill="currentColor" d="M6.5 4h3a1 1 0 0 1 1 1v14a1 1 0 0 1-1 1h-3a1 1 0 0 1-1-1V5a1 1 0 0 1 1-1ZM14.5 4h3a1 1 0 0 1 1 1v14a1 1 0 0 1-1 1h-3a1 1 0 0 1-1-1V5a1 1 0 0 1 1-1Z" /></Icon>;
/** One beat: an arrowhead alone. */
export const BackIcon = () => <Icon><path {...line} d="M15 5l-7 7 7 7" /></Icon>;
export const ForwardIcon = () => <Icon><path {...line} d="M9 5l7 7-7 7" /></Icon>;
/** To the next token: an arrowhead against a bar. */
export const PreviousIcon = () => <Icon><path {...line} d="M18 5l-7 7 7 7M6 5v14" /></Icon>;
export const NextIcon = () => <Icon><path {...line} d="M6 5l7 7-7 7M18 5v14" /></Icon>;
/** From the sink to the value. */
export const FeedIcon = () => <Icon><path {...line} d="M4 12h15M13 6l6 6-6 6" /></Icon>;
