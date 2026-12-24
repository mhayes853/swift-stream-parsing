import { useMemo } from "react";
import type { MouseEvent } from "react";
import { cx } from "../lib/cx";
import { hex, utf8Glyphs } from "./lib/format";
import type { TapeMark } from "./lib/scene";
import { tapeKindAt } from "./lib/scene";
import { byteStates, chunkStarts } from "./lib/tape";
import type { Step, WalkthroughTrace } from "./types";

/**
 * The document, one cell per byte, drawn once and kept on screen. What changes from step to step
 * is which bytes have arrived, which have been consumed, and which the current frame is touching.
 */
export function Tape({
  trace,
  step,
  marks,
  onSeek
}: {
  trace: WalkthroughTrace;
  step: Step;
  marks: TapeMark[];
  onSeek: (offset: number) => void;
}) {
  const glyphs = useMemo(() => utf8Glyphs(trace.bytes), [trace]);
  const starts = useMemo(() => chunkStarts(trace), [trace]);
  const states = byteStates(trace, step);
  const arrived = states.filter((state) => state !== "pending").length;

  const click = (event: MouseEvent) => {
    const cell = (event.target as HTMLElement).closest<HTMLElement>("[data-offset]");
    if (cell) onSeek(Number(cell.dataset.offset));
  };

  return (
    <div className="wt-tape">
      <div className="wt-tape-head">
        <span>input</span>
        <span className="wt-tape-count">
          {arrived} of {trace.bytes.length} bytes arrived
        </span>
      </div>
      {/* A pointer shortcut to a step; the scrubber and the step buttons reach every step from
          the keyboard. */}
      <div className="wt-tape-bytes" onClick={click}>
        {trace.bytes.map((byte, offset) => {
          const chunk = starts.get(offset);
          return (
            <i
              key={offset}
              data-offset={offset}
              className={cx("wt-byte", states[offset], tapeKindAt(offset, marks), chunk !== undefined && offset > 0 && "chunk-start")}
              title={`byte ${offset} · 0x${hex(byte)}${chunk !== undefined ? ` · chunk ${chunk + 1} starts` : ""}`}
            >
              {glyphs[offset]}
            </i>
          );
        })}
      </div>
    </div>
  );
}
