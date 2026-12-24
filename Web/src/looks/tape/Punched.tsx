import { memo, useMemo } from "react";
import type { WalkthroughTrace } from "../../walkthrough/types";
import { FEED_ROW, ROWS, type TapeLayout, holes, printed } from "./tape";

/** A circle as a path, so every hole on the tape is one element. */
const hole = (cx: number, cy: number, r: number) => `M${(cx - r).toFixed(1)} ${cy.toFixed(1)}a${r} ${r} 0 1 0 ${2 * r} 0a${r} ${r} 0 1 0 ${-2 * r} 0`;

/** The geometry of a column, from the width of one. */
export function tapeMetrics(cell: number) {
  const pitch = cell * 0.5;
  const top = 18;
  const print = Math.round(cell * 0.95);
  return { pitch, top, print, height: top + ROWS * pitch + print + 8 };
}

/**
 * The document as punched tape: a column for every byte with a hole for each bit that is set,
 * the feed holes between channels 3 and 4, and the character printed beneath. Chunks are
 * separate lengths joined by a splice. Drawn once; the deck only slides it.
 */
export const PunchedTape = memo(function PunchedTape({ trace, layout }: { trace: WalkthroughTrace; layout: TapeLayout }) {
  const { cell, splice, starts, width } = layout;
  const { pitch, top, print, height } = tapeMetrics(cell);
  const { data, feed } = useMemo(() => {
    const data: string[] = [];
    const feed: string[] = [];
    for (const chunk of trace.chunks) {
      for (let i = 0; i < chunk.length; i++) {
        const cx = starts[chunk.index] + (i + 0.5) * cell;
        feed.push(hole(cx, top + (FEED_ROW + 0.5) * pitch, pitch * 0.2));
        for (const row of holes(trace.bytes[chunk.offset + i])) data.push(hole(cx, top + (row + 0.5) * pitch, pitch * 0.36));
      }
    }
    return { data: data.join(""), feed: feed.join("") };
  }, [trace, starts, cell, pitch, top]);

  return (
    <svg className="tape-svg" width={width} height={height} viewBox={`0 0 ${width} ${height}`} aria-hidden="true">
      {trace.chunks.map((chunk) => {
        const x = starts[chunk.index];
        const length = chunk.length * cell;
        return (
          <g key={chunk.index}>
            <rect className="tape-paper" x={x} y={0} width={length} height={height} rx={3} />
            <text className="tape-chunk-name" x={x + 5} y={12}>
              {chunk.length > 4 ? `chunk ${chunk.index + 1} · ${chunk.length} B` : chunk.index + 1}
            </text>
            {chunk.index > 0 && <rect className="tape-splice" x={x - splice - 7} y={8} width={splice + 14} height={height - 16} rx={2} />}
          </g>
        );
      })}
      <path className="tape-holes" d={data} />
      <path className="tape-feed" d={feed} />
      {trace.chunks.map((chunk) =>
        Array.from({ length: chunk.length }, (_, i) => {
          const { text, hex } = printed(trace.bytes[chunk.offset + i]);
          return (
            <text
              key={chunk.offset + i}
              className={hex ? "tape-print hex" : "tape-print"}
              x={starts[chunk.index] + (i + 0.5) * cell}
              y={top + ROWS * pitch + print * 0.78}
              fontSize={hex ? print * 0.46 : print * 0.72}
            >
              {text}
            </text>
          );
        })
      )}
    </svg>
  );
});

/** A reel: a hub with three windows, and the tape wound on it out to `pack` of its radius. */
export function Reel({ pack }: { pack: number }) {
  return (
    <svg className="tape-reel-svg" viewBox="-50 -50 100 100" aria-hidden="true">
      <circle className="tape-reel-flange" r={48} />
      <circle className="tape-reel-pack" r={18 + 28 * Math.min(Math.max(pack, 0), 1)} />
      <g className="tape-reel-hub">
        <circle r={17} />
        {[0, 120, 240].map((turn) => (
          <rect key={turn} x={-3.5} y={-14} width={7} height={9} rx={2} transform={`rotate(${turn})`} />
        ))}
        <circle className="tape-reel-spindle" r={3.5} />
      </g>
    </svg>
  );
}

/** A mask of punched holes that spells `label`, a column per character, to tile along a rule. */
export function punchMask(label: string, cell: number): { url: string; width: number; height: number } {
  const pitch = cell * 0.5;
  const bytes = [...new TextEncoder().encode(`${label} `)];
  const height = ROWS * pitch;
  const paths = bytes
    .map((byte, i) => {
      const cx = (i + 0.5) * cell;
      return hole(cx, (FEED_ROW + 0.5) * pitch, pitch * 0.2) + holes(byte).map((row) => hole(cx, (row + 0.5) * pitch, pitch * 0.36)).join("");
    })
    .join("");
  const width = bytes.length * cell;
  const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="${width}" height="${height}" viewBox="0 0 ${width} ${height}"><path d="${paths}"/></svg>`;
  return { url: `url("data:image/svg+xml,${encodeURIComponent(svg)}")`, width, height };
}
