import { useEffect, useMemo, useRef, useState } from "react";
import { useMediaQuery } from "../../components/hooks";
import { demoValue, stoppedIn } from "../../home/demo";
import { useFeed } from "../../home/useFeed";
import { cx } from "../../lib/cx";
import { valueRows, valueText } from "../../walkthrough/lib/describe";
import type { WalkthroughTrace } from "../../walkthrough/types";
import { PunchedTape, Reel, tapeMetrics } from "./Punched";
import { SPEEDS, digits, glide, knobAt, meterLit, tapeBytes, tapeLayout, tapeX } from "./tape";

const METER = 14;
const WHEEL = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9];

/**
 * The recording as a punched tape on a reader. The read head is fixed; what has passed under it
 * has arrived. The deck runs the tape by itself once, a chunk at a time, and the reader can take
 * hold of it: drag or throw it, step it with the arrow keys, wind it back. The value beside it is
 * the recording's for however many bytes are past the head.
 */
export function TapeDemo({ trace }: { trace: WalkthroughTrace }) {
  const [speed, setSpeed] = useState(2);
  const feed = useFeed<HTMLDivElement>(trace, { rate: SPEEDS[speed], pauseMs: 520 });
  const { frame, bytes, running, still } = feed;
  const total = trace.bytes.length;
  const small = useMediaQuery("(max-width: 640px)");
  const layout = useMemo(() => tapeLayout(trace, small ? 16 : 22, small ? 22 : 30), [trace, small]);
  const { height } = tapeMetrics(layout.cell);
  const x = tapeX(trace, layout, bytes);
  const [held, setHeld] = useState(false);
  const [touched, setTouched] = useState(false);
  const lit = useMeter(bytes);

  // The reader's hand on the tape: where the drag started, and its last few positions for the
  // throw. `coast` is the frame loop that carries a thrown tape on.
  const drag = useRef<{ from: number; tape: number; trail: { time: number; x: number }[] } | null>(null);
  const coast = useRef(0);
  const place = (at: number) => feed.seek(tapeBytes(trace, layout, Math.min(Math.max(at, 0), layout.width)));
  useEffect(() => () => cancelAnimationFrame(coast.current), []);

  const grab = (event: React.PointerEvent<HTMLDivElement>) => {
    if (event.button !== 0) return;
    cancelAnimationFrame(coast.current);
    event.currentTarget.setPointerCapture?.(event.pointerId);
    drag.current = { from: event.clientX, tape: x, trail: [{ time: event.timeStamp, x: event.clientX }] };
    setHeld(true);
    setTouched(true);
    feed.pause();
  };
  const pull = (event: React.PointerEvent<HTMLDivElement>) => {
    const hand = drag.current;
    if (!hand) return;
    hand.trail = [...hand.trail.filter((point) => event.timeStamp - point.time < 90), { time: event.timeStamp, x: event.clientX }];
    place(hand.tape - (event.clientX - hand.from));
  };
  const release = (event: React.PointerEvent<HTMLDivElement>) => {
    const hand = drag.current;
    if (!hand) return;
    drag.current = null;
    setHeld(false);
    const [first] = hand.trail;
    const span = event.timeStamp - first.time;
    let velocity = span > 0 ? (-(event.clientX - first.x) / span) * 1000 : 0;
    if (still || Math.abs(velocity) < 120 || typeof requestAnimationFrame === "undefined") return;
    let at = hand.tape - (event.clientX - hand.from);
    let before: number | null = null;
    const carry = (now: number) => {
      const next = glide(at, velocity, before === null ? 0 : Math.min(now - before, 50));
      before = now;
      at = next.x;
      velocity = next.velocity;
      place(at);
      if (velocity !== 0 && at > 0 && at < layout.width) coast.current = requestAnimationFrame(carry);
    };
    coast.current = requestAnimationFrame(carry);
  };

  const toChunk = (direction: 1 | -1) => {
    const ends = [0, ...trace.chunks.map((chunk) => chunk.offset + chunk.length)];
    const next = direction > 0 ? ends.find((end) => end > frame.arrived) : ends.reverse().find((end) => end < frame.arrived);
    feed.seek(next ?? (direction > 0 ? total : 0));
  };
  const keys = (event: React.KeyboardEvent) => {
    const moves: Record<string, () => void> = {
      ArrowRight: () => feed.seek(frame.arrived + 1),
      ArrowLeft: () => feed.seek(frame.arrived - 1),
      PageDown: () => toChunk(1),
      PageUp: () => toChunk(-1),
      Home: () => feed.seek(0),
      End: () => feed.seek(total),
      " ": () => (running ? feed.pause() : feed.play())
    };
    const move = moves[event.key];
    if (!move) return;
    event.preventDefault();
    cancelAnimationFrame(coast.current);
    setTouched(true);
    move();
  };
  const wheel = (event: React.WheelEvent) => {
    if (Math.abs(event.deltaX) <= Math.abs(event.deltaY)) return;
    cancelAnimationFrame(coast.current);
    place(x + event.deltaX);
  };

  const chunk = trace.chunks[frame.chunk];
  const rows = valueRows(trace.model.members, demoValue(trace, frame.arrived));
  // Each value sits over an unseen copy of what it ends as, so the slip is its final height from
  // the first frame.
  const final = useMemo(() => valueRows(trace.model.members, demoValue(trace, total)).map(valueText), [trace, total]);
  const status = frame.done
    ? "complete"
    : running
      ? frame.waiting
        ? "waiting for bytes"
        : "receiving"
      : frame.arrived === 0
        ? "tape at the start"
        : frame.waiting
          ? `held at the end of chunk ${frame.chunk + 1}`
          : `held ${stoppedIn(trace, frame.arrived)}`;
  const lamp = frame.done ? "done" : held ? "held" : running && !frame.waiting ? "on" : "wait";
  const progress = bytes / total;

  return (
    <div ref={feed.ref} className={cx("tape-demo", held && "held", running && "running")}>
      <section className="tape-deck" aria-label="Bytes on the wire">
        <div className="tape-reel" style={{ "--turn": `${(x / 46) * 57.3}deg` } as React.CSSProperties}>
          <Reel pack={progress} />
        </div>
        <div
          className="tape-window"
          role="slider"
          tabIndex={0}
          aria-label="Bytes fed to the parser"
          aria-valuemin={0}
          aria-valuemax={total}
          aria-valuenow={frame.arrived}
          aria-valuetext={`${frame.arrived} of ${total} bytes, chunk ${frame.chunk + 1} of ${trace.chunks.length}`}
          style={{ height: height + 28 }}
          onPointerDown={grab}
          onPointerMove={pull}
          onPointerUp={release}
          onPointerCancel={release}
          onKeyDown={keys}
          onWheel={wheel}
        >
          <div className="tape-strip" style={{ transform: `translate3d(${-x.toFixed(2)}px, 0, 0)` }}>
            <PunchedTape trace={trace} layout={layout} />
          </div>
          <div className="tape-shade" />
          <div className="tape-head" data-lamp={lamp}>
            <i />
            <span>read head</span>
          </div>
          {!touched && !still && <p className="tape-hint">drag the tape</p>}
        </div>
        <div className="tape-reel" style={{ "--turn": `${(x / 46) * 57.3}deg` } as React.CSSProperties}>
          <Reel pack={1 - progress} />
        </div>
      </section>

      <div className="tape-console">
        <div className="tape-controls">
          <div className="tape-keys">
            <button className="tape-key" onClick={() => feed.seek(0)} aria-label="Rewind" disabled={frame.arrived === 0}>
              <span aria-hidden="true">«</span>
            </button>
            {!still && (
              <button className="tape-key go" onClick={running ? feed.pause : feed.play} aria-label={running ? "Pause" : frame.done ? "Replay" : "Play"}>
                <span aria-hidden="true">{running ? "❙❙" : "▶"}</span>
              </button>
            )}
            <button className="tape-key" onClick={() => toChunk(1)} aria-label="Feed the next chunk" disabled={frame.done}>
              <span aria-hidden="true">+1</span>
            </button>
          </div>

          {!still && <Knob speed={speed} onChange={setSpeed} />}

          <div className="tape-gauges">
            <div className="tape-counter">
              <span className="tape-label">bytes in</span>
              <span className="tape-odometer" aria-hidden="true">
                {digits(frame.arrived, 3).map((digit, place) => (
                  <span key={place} className="tape-digit">
                    <span style={{ transform: `translateY(${-digit * 10}%)` }}>
                      {WHEEL.map((each) => (
                        <b key={each}>{each}</b>
                      ))}
                    </span>
                  </span>
                ))}
              </span>
              <span className="tape-count">
                {frame.arrived} / {total} B
              </span>
            </div>
            <div className="tape-meter" aria-hidden="true">
              <span className="tape-label">feed</span>
              <span className="tape-leds">
                {Array.from({ length: METER }, (_, i) => (
                  <i key={i} className={cx(i < lit && "lit", i >= METER - 3 && "hot")} />
                ))}
              </span>
            </div>
          </div>
          <p className="tape-legend" aria-hidden="true">
            <span>
              <kbd>←</kbd>
              <kbd>→</kbd>a byte
            </span>
            <span>
              <kbd>PgUp</kbd>
              <kbd>PgDn</kbd>a chunk
            </span>
            <span>
              <kbd>Space</kbd>run
            </span>
          </p>
          <p className="tape-status" data-lamp={lamp}>
            <i aria-hidden="true" />
            {status}
            <span>
              chunk {frame.chunk + 1} of {trace.chunks.length}
              {chunk.length > 0 && ` · ${chunk.length} B`}
            </span>
          </p>
        </div>

        <section className="tape-slip" aria-label="Value readable so far" aria-hidden="true">
          <header>
            <b>{trace.model.typeName}</b>
            <span>readable now</span>
          </header>
          {rows.map((row, index) => {
            const text = valueText(row);
            return (
              <div key={row.path} className="tape-member" style={{ paddingLeft: row.depth * 18 }}>
                <span className="tape-member-key">{row.key}</span>
                {!row.container && (
                  <span className="tape-cell">
                    <span className="tape-val sizer">{final[index] ?? "nil"}</span>
                    <span className={cx("tape-val", text === undefined && "unset", row.streaming && "streaming", `k-${row.kind}`)}>{text ?? "nil"}</span>
                  </span>
                )}
              </div>
            );
          })}
        </section>
      </div>
    </div>
  );
}

/** The speed knob: four detents. Turned by dragging up or down, by the arrow keys, or a click
 *  for the next one round. */
function Knob({ speed, onChange }: { speed: number; onChange: (speed: number) => void }) {
  const turn = useRef<{ y: number; from: number; moved: boolean } | null>(null);
  return (
    <div className="tape-knob-set">
      <span className="tape-label">speed</span>
      <div
        className="tape-knob"
        role="slider"
        tabIndex={0}
        aria-label="Tape speed"
        aria-valuemin={0}
        aria-valuemax={SPEEDS.length - 1}
        aria-valuenow={speed}
        aria-valuetext={`${SPEEDS[speed]} bytes a second`}
        style={{ "--turn": `${-60 + speed * 40}deg` } as React.CSSProperties}
        onPointerDown={(event) => {
          event.currentTarget.setPointerCapture?.(event.pointerId);
          turn.current = { y: event.clientY, from: speed, moved: false };
        }}
        onPointerMove={(event) => {
          if (!turn.current) return;
          const next = knobAt(turn.current.from, event.clientY - turn.current.y);
          if (Math.abs(event.clientY - turn.current.y) > 6) turn.current.moved = true;
          if (next !== speed) onChange(next);
        }}
        onPointerUp={() => {
          if (turn.current && !turn.current.moved) onChange((speed + 1) % SPEEDS.length);
          turn.current = null;
        }}
        onPointerCancel={() => (turn.current = null)}
        onKeyDown={(event) => {
          const step = event.key === "ArrowUp" || event.key === "ArrowRight" ? 1 : event.key === "ArrowDown" || event.key === "ArrowLeft" ? -1 : 0;
          if (step === 0) return;
          event.preventDefault();
          onChange(Math.min(Math.max(speed + step, 0), SPEEDS.length - 1));
        }}
      >
        <i />
      </div>
      <span className="tape-knob-scale" aria-hidden="true">
        {SPEEDS.map((each, index) => (
          <b key={each} className={cx(index === speed && "on")}>
            {each}
          </b>
        ))}
        <em>B/s</em>
      </span>
    </div>
  );
}

/** How many of the feed meter's segments are lit: the rate the count is changing at, by itself
 *  or under the reader's hand, falling back to nothing when it stops. */
function useMeter(bytes: number): number {
  const [lit, setLit] = useState(0);
  const last = useRef({ bytes, time: 0, rate: 0 });
  useEffect(() => {
    const now = performance.now();
    const previous = last.current;
    const dt = now - previous.time;
    if (previous.time !== 0 && dt > 0 && bytes !== previous.bytes) {
      const rate = previous.rate + (((bytes - previous.bytes) / dt) * 1000 - previous.rate) * 0.3;
      last.current = { bytes, time: now, rate };
      setLit(meterLit(rate, METER));
    } else {
      last.current = { ...previous, bytes, time: now };
    }
    const rest = window.setTimeout(() => {
      last.current = { ...last.current, rate: 0 };
      setLit(0);
    }, 140);
    return () => window.clearTimeout(rest);
  }, [bytes]);
  return lit;
}
