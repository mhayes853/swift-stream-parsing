import { useMemo, useState } from "react";
import type { CSSProperties, MouseEvent } from "react";
import { useLookId } from "../fx/look";
import { cx } from "../lib/cx";
import { hex, utf8Glyphs } from "./lib/format";
import type { TapeMark } from "./lib/scene";
import { tapeKindAt } from "./lib/scene";
import { byteStates, chunkStarts, tapeFocus } from "./lib/tape";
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
  const flow = useLookId() === "flow";
  const [follow, setFollow] = useState(true);
  const zoom = flow && follow;
  const glyphs = useMemo(() => utf8Glyphs(trace.bytes), [trace]);
  const starts = useMemo(() => chunkStarts(trace), [trace]);
  const states = byteStates(trace, step);
  const arrived = states.filter((state) => state !== "pending").length;
  const firstArriving = states.indexOf("arriving");

  const click = (event: MouseEvent) => {
    const cell = (event.target as HTMLElement).closest<HTMLElement>("[data-offset]");
    if (cell) onSeek(Number(cell.dataset.offset));
  };

  return (
    <div className={cx("wt-tape", zoom && "following")}>
      <div className="wt-tape-head">
        <span>Input</span>
        {flow && (
          <div className="wt-switch" role="group" aria-label="Input view">
            <button aria-pressed={follow} onClick={() => setFollow(true)}>Follow</button>
            <button aria-pressed={!follow} onClick={() => setFollow(false)}>All bytes</button>
          </div>
        )}
        <span className="wt-tape-count">
          {arrived} of {trace.bytes.length} bytes arrived
        </span>
      </div>
      {/* A pointer shortcut to a step; the scrubber and the step buttons reach every step from
          the keyboard. */}
      <div className="wt-tape-strip">
        {zoom && <span className="wt-byte-labels"><span>Offset</span><span>Byte</span><span>Hex</span></span>}
        <div className="wt-tape-viewport">
          <div className="wt-tape-bytes" onClick={click}
            style={zoom ? ({ "--wt-focus": tapeFocus(step, marks) } as CSSProperties) : undefined}
          >
            {trace.bytes.map((byte, offset) => {
              const chunk = starts.get(offset);
              return (
                <i
                  key={offset}
                  data-offset={offset}
                  data-hex={zoom ? hex(byte) : undefined}
                  className={cx("wt-byte", states[offset], tapeKindAt(offset, marks), chunk !== undefined && offset > 0 && "chunk-start")}
                  // A chunk lands left to right: each arriving byte waits its place in the chunk.
                  style={states[offset] === "arriving" ? ({ "--i": offset - firstArriving } as CSSProperties) : undefined}
                  title={`byte ${offset} · 0x${hex(byte)}${chunk !== undefined ? ` · chunk ${chunk + 1} starts` : ""}`}
                >
                  {glyphs[offset]}
                </i>
              );
            })}
          </div>
        </div>
      </div>
      <p className="wt-tape-legend" aria-hidden="true">
        <span>
          <i className="l-now" /> this step
        </span>
        <span>
          <i className="l-window" /> in the register
        </span>
        <span>
          <i className="l-cursor" /> resolved
        </span>
        <span>
          <i className="l-pending" /> not arrived
        </span>
      </p>
    </div>
  );
}
