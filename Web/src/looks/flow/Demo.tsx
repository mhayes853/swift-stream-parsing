import { memo, useEffect, useMemo } from "react";
import type { CSSProperties, KeyboardEvent } from "react";
import { demoValue, frameAt } from "../../home/demo";
import { cx } from "../../lib/cx";
import { valueRows, valueText } from "../../walkthrough/lib/describe";
import type { WalkthroughTrace } from "../../walkthrough/types";
import { setReceiving } from "./current";
import "./demo.css";
import { FLIGHT_MS, type SlotState, chunkFill, cutBytes, launch, nextBoundary, slotState, slots } from "./pour";
import { usePour } from "./usePour";

/**
 * The recording's document, carried in on the current. Each character flies from upstream into a
 * slot that was there from the start, and the value beside it is the one the parser held once
 * those bytes were in. It runs by itself until the reader sends a chunk; from then on a press is
 * a chunk.
 */
export function FlowDemo({ trace }: { trace: WalkthroughTrace }) {
  const { ref, sent, landed, running, still, send, goTo, play, replay } = usePour<HTMLDivElement>(trace);
  const total = trace.bytes.length;
  const frame = frameAt(trace, landed);
  const moving = sent !== landed || (!frame.waiting && !frame.done);
  const places = useMemo(() => slots(trace), [trace]);

  // The river runs faster while bytes are arriving.
  useEffect(() => {
    setReceiving(moving);
    return () => setReceiving(false);
  }, [moving]);

  const status = frame.done ? "complete" : moving ? "receiving" : "waiting for bytes";
  const emptied = sent >= total;
  const due = emptied ? trace.chunks[0].length : nextBoundary(trace, sent) - sent;
  const keys = (event: KeyboardEvent) => {
    if (event.key !== " " && event.key !== "Enter") return;
    event.preventDefault();
    if (!event.repeat) send();
  };

  return (
    <div
      ref={ref}
      className={cx("flow-demo", moving && "moving", frame.done && "done")}
      style={{ "--flow-flight": `${FLIGHT_MS}ms` } as CSSProperties}
    >
      <section className="flow-stream" aria-label="Bytes on the wire">
        <header>
          <span className="flow-status" role="status">
            <i aria-hidden="true" />
            {status}
          </span>
          <span className="flow-count">
            {landed} / {total} B
          </span>
        </header>
        <div className="flow-document" role="button" tabIndex={0} aria-label="The stream: press to send the next chunk" onClick={send} onKeyDown={keys}>
          {/* Hidden from a screen reader: it changes many times a second. The walkthrough below
              holds the same recording in a form that can be read. */}
          <p aria-hidden="true">
            {places.map((slot, index) => {
              const state = slotState(slot, sent, landed);
              return (
                <Char
                  key={slot.start}
                  char={slot.char}
                  index={index}
                  state={state}
                  fresh={slot.chunk === frame.chunk && !frame.done}
                  opens={slot.opens}
                  cut={state === "cut" ? cutBytes(trace, slot, landed).join(" ") : undefined}
                />
              );
            })}
          </p>
        </div>
        <div className="flow-controls">
          <button className="cta primary flow-send" onClick={send}>
            {emptied ? "Start again" : "Send next chunk"}
            <span className="flow-due">{due} B</span>
          </button>
          {!still && (
            <button className="flow-run" onClick={frame.done ? replay : play} disabled={running || (moving && !frame.done)}>
              {frame.done ? "Replay" : "Let it run"}
            </button>
          )}
          <span className="flow-chunk">
            chunk {frame.chunk + 1} of {trace.chunks.length}
          </span>
        </div>
        <div className="flow-stones" role="group" aria-label="Chunks">
          {trace.chunks.map(({ index, offset, length }) => (
            <button
              key={index}
              className={cx(chunkFill(trace, index, landed) === 1 && "in", index === frame.chunk && landed > 0 && "now")}
              style={{ "--flow-fill": chunkFill(trace, index, landed) } as CSSProperties}
              onClick={() => goTo(offset + length)}
              aria-label={`To the end of chunk ${index + 1}, ${length} bytes`}
              title={`chunk ${index + 1} · ${length} B`}
            >
              <span>{index + 1}</span>
            </button>
          ))}
        </div>
      </section>
      <Value trace={trace} landed={landed} />
    </div>
  );
}

/** One character's slot. It is laid out from the first frame and only changes state. */
const Char = memo(function Char({ char, index, state, fresh, opens, cut }: {
  char: string;
  index: number;
  state: SlotState;
  fresh: boolean;
  opens: boolean;
  cut?: string;
}) {
  const from = useMemo(() => {
    const { dx, dy, turn } = launch(index);
    return { "--flow-dx": `${dx.toFixed(0)}px`, "--flow-dy": `${dy.toFixed(0)}px`, "--flow-turn": `${turn.toFixed(0)}deg` } as CSSProperties;
  }, [index]);
  return (
    <span className={cx("flow-ch", state, fresh && "fresh", opens && "opens")} style={from} data-cut={cut}>
      {char}
    </span>
  );
});

/** The value readable once `landed` bytes are in, each member laid over an unseen copy of what
 *  it ends as, so the panel is its final height from the first frame. */
function Value({ trace, landed }: { trace: WalkthroughTrace; landed: number }) {
  const { members, typeName } = trace.model;
  const rows = valueRows(members, demoValue(trace, landed));
  const final = useMemo(() => valueRows(members, demoValue(trace, trace.bytes.length)).map(valueText), [members, trace]);
  return (
    <section className="flow-value" aria-label="Value readable so far" aria-hidden="true">
      <header>
        <span className="flow-type">{typeName}</span>
        <span>readable now</span>
      </header>
      <div className="flow-members">
        {rows.map((row, index) => {
          const text = valueText(row);
          return (
            <div key={row.path} className={cx("flow-member", row.container && "container", row.depth > 0 && "inner", text !== undefined && "set")}>
              <span className="flow-key">{row.key}</span>
              {!row.container && (
                <span className="flow-cell">
                  <span className="flow-val sizer">{final[index] ?? "nil"}</span>
                  {/* Keyed by whether it is set, so a value surfaces once and a string that is
                      still arriving only grows. */}
                  <span
                    key={text === undefined ? "nil" : "set"}
                    className={cx("flow-val", text === undefined && "unset", row.streaming && "streaming", `k-${row.kind}`)}
                  >
                    {text ?? "nil"}
                  </span>
                </span>
              )}
            </div>
          );
        })}
      </div>
    </section>
  );
}
