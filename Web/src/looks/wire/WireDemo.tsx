import { useMemo, useState } from "react";
import { useStream } from "../../fx/stream";
import { demoValue, splitDocument, stoppedIn } from "../../home/demo";
import { useFeed } from "../../home/useFeed";
import { cx } from "../../lib/cx";
import { valueRows, valueText } from "../../walkthrough/lib/describe";
import type { WalkthroughTrace } from "../../walkthrough/types";
import { BAUDS, DEFAULT_BAUD, charactersPerSecond } from "./wire";

/**
 * The recording sent down a line. It is sent once by itself, a chunk at a time. Then the line is
 * the reader's: bytes go for as long as the key is held and stop where it is let go, in the
 * middle of a string or a number as easily as between two chunks, and the value beside it is
 * the recording's for that count.
 */
export function WireDemo({ trace }: { trace: WalkthroughTrace }) {
  const line = useStream().rate ?? charactersPerSecond(BAUDS[DEFAULT_BAUD].baud);
  // Once the reader has sent a byte the line is theirs: nothing more is sent without the key.
  const [manual, setManual] = useState(false);
  const [down, setDown] = useState(false);
  const feed = useFeed<HTMLDivElement>(trace, { rate: line, pauseMs: manual ? 0 : 520 });
  const { frame, running, still } = feed;
  const total = trace.bytes.length;

  const press = () => {
    if (down) return;
    setManual(true);
    setDown(true);
    feed.play();
  };
  const lift = () => {
    if (!down) return;
    setDown(false);
    feed.pause();
  };
  const step = (bytes: number) => {
    setManual(true);
    feed.seek(bytes);
  };

  const chunk = trace.chunks[frame.chunk];
  const { seen, unseen } = splitDocument(trace, frame.arrived);
  const earlier = splitDocument(trace, chunk.offset).seen;
  const rows = valueRows(trace.model.members, demoValue(trace, frame.arrived));
  const final = useMemo(() => valueRows(trace.model.members, demoValue(trace, total)).map(valueText), [trace, total]);
  const status = frame.done
    ? "end of transmission"
    : running
      ? manual
        ? "sending"
        : frame.waiting && frame.arrived > 0
          ? `chunk ${frame.chunk + 1} ended, waiting for bytes`
          : "receiving"
      : frame.arrived === 0
        ? "line idle"
        : `stalled ${frame.waiting ? `at the end of chunk ${frame.chunk + 1}` : stoppedIn(trace, frame.arrived)}, value readable`;

  return (
    <div ref={feed.ref} className={cx("wire-demo", down && "down", running && "running", frame.done && "done")}>
      <section className="wire-tx" aria-label="Bytes on the wire">
        <header>
          <span>line 01</span>
          <span className="wire-count">
            {frame.arrived} / {total} B
          </span>
          <span>
            chunk {frame.chunk + 1} of {trace.chunks.length}
          </span>
        </header>
        {/* Hidden from a screen reader: it changes many times a second. The walkthrough below
            holds the same recording in a form that can be read. */}
        <pre aria-hidden="true">
          <span className="old">{earlier}</span>
          <span className="fresh">{seen.slice(earlier.length)}</span>
          {!frame.done && <span className="wire-caret" />}
          <span className="unseen">{unseen}</span>
        </pre>
        <div className="wire-chunks" aria-hidden="true">
          {trace.chunks.map((each) => (
            <i
              key={each.index}
              style={{ flexGrow: each.length, "--filled": Math.min(Math.max((frame.arrived - each.offset) / each.length, 0), 1) } as React.CSSProperties}
            />
          ))}
        </div>
      </section>

      <section className="wire-rx" aria-label="Value readable so far" aria-hidden="true">
        <header>
          <span>{trace.model.typeName}</span>
          <span>readable now</span>
        </header>
        <div className="wire-members">
          {rows.map((row, index) => {
            const text = valueText(row);
            return (
              <div key={row.path} className="wire-member" style={{ paddingLeft: row.depth * 18 }}>
                <span className="wire-key-name">{row.key}</span>
                {!row.container && (
                  <span className="wire-cell">
                    <span className="wire-val sizer">{final[index] ?? "nil"}</span>
                    <span className={cx("wire-val", text === undefined && "unset", row.streaming && "streaming", `k-${row.kind}`)}>{text ?? "nil"}</span>
                  </span>
                )}
              </div>
            );
          })}
        </div>
      </section>

      <div className="wire-keys">
        {!still && (
          <button
            className="wire-send"
            data-label={frame.done ? "Hold to send again" : "Hold to send"}
            style={{ "--sent": frame.arrived / total } as React.CSSProperties}
            onPointerDown={(event) => {
              if (event.button !== 0) return;
              event.currentTarget.setPointerCapture?.(event.pointerId);
              press();
            }}
            onPointerUp={lift}
            onPointerCancel={lift}
            onKeyDown={(event) => {
              if ((event.key === " " || event.key === "Enter") && !event.repeat) press();
            }}
            onKeyUp={(event) => {
              if (event.key === " " || event.key === "Enter") lift();
            }}
            onBlur={lift}
            onContextMenu={(event) => event.preventDefault()}
          >
            {frame.done ? "Hold to send again" : "Hold to send"}
            <small>let go anywhere</small>
          </button>
        )}
        <button className="wire-step" onClick={() => step(frame.arrived + 1)} disabled={frame.done}>
          +1 byte
        </button>
        <button className="wire-step" onClick={() => step(0)} disabled={frame.arrived === 0}>
          Clear
        </button>
      </div>
      <p className="wire-status">{status}</p>
    </div>
  );
}
