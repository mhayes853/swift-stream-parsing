import { useEffect, useMemo, useRef, useState } from "react";
import { cx } from "../lib/cx";
import { valueRows, valueText } from "../walkthrough/lib/describe";
import type { WalkthroughTrace } from "../walkthrough/types";
import type { DemoFrame } from "./demo";
import { demoEnd, demoFrame, demoValue, splitDocument } from "./demo";
import { prefersReducedMotion, useInView } from "./useInView";

/**
 * The recording on a loop: the document arriving a chunk at a time on the left, the value the
 * parser held at that point on the right. Nothing here is typed in by hand — the bytes, the
 * chunk boundaries and every intermediate value are the recording's.
 */
export function StreamDemo({ trace }: { trace: WalkthroughTrace }) {
  const [ref, inView] = useInView<HTMLDivElement>();
  const [frame, setFrame] = useState<DemoFrame>(() => (prefersReducedMotion() ? demoEnd(trace) : demoFrame(trace, 0)));
  const elapsed = useRef(0);

  useEffect(() => {
    if (prefersReducedMotion() || !inView || typeof requestAnimationFrame === "undefined") return;
    let handle = 0;
    const origin = performance.now() - elapsed.current;
    const tick = (now: number) => {
      elapsed.current = now - origin;
      const next = demoFrame(trace, elapsed.current);
      setFrame((previous) =>
        previous.arrived === next.arrived && previous.waiting === next.waiting && previous.done === next.done ? previous : next
      );
      handle = requestAnimationFrame(tick);
    };
    handle = requestAnimationFrame(tick);
    return () => cancelAnimationFrame(handle);
  }, [trace, inView]);

  const chunk = trace.chunks[frame.chunk];
  const { seen, unseen } = splitDocument(trace, frame.arrived);
  const earlier = splitDocument(trace, chunk.offset).seen;
  const rows = valueRows(trace.model.members, demoValue(trace, frame.arrived));
  // Each value is laid over an unseen copy of what it will end as, so the panel is its final
  // height from the first frame and nothing below it moves as a string wraps.
  const final = useMemo(
    () => valueRows(trace.model.members, demoValue(trace, trace.bytes.length)).map(valueText),
    [trace]
  );
  const status = frame.done ? "complete" : frame.waiting ? "waiting for bytes" : "receiving";

  return (
    <div ref={ref} className={cx("demo", frame.waiting && "waiting", frame.done && "done")}>
      <section className="demo-panel demo-wire" aria-label="Bytes on the wire">
        <header>
          <span className="demo-tag">wire</span>
          <span className="demo-status">
            <i aria-hidden="true" />
            {status}
          </span>
          <span className="demo-count">
            {frame.arrived} / {trace.bytes.length} B
          </span>
        </header>
        {/* Hidden from a screen reader: it changes sixty times a second. The walkthrough below
            holds the same recording in a form that can be read. */}
        <pre aria-hidden="true">
          <span className="old">{earlier}</span>
          <span className="fresh">{seen.slice(earlier.length)}</span>
          {!frame.done && <span className="demo-caret" />}
          <span className="unseen">{unseen}</span>
        </pre>
        <div className="demo-chunks" aria-hidden="true">
          {trace.chunks.map((each) => (
            <i
              key={each.index}
              className={cx(each.index < frame.chunk && "in", each.index === frame.chunk && (frame.waiting || frame.done ? "in" : "now"))}
              style={{ flexGrow: each.length }}
            />
          ))}
          <span>
            chunk {frame.chunk + 1} of {trace.chunks.length}
          </span>
        </div>
      </section>

      <div className="demo-pipe" aria-hidden="true">
        <i />
        <i />
        <i />
      </div>

      <section className="demo-panel demo-value" aria-label="Value readable so far" aria-hidden="true">
        <header>
          <span className="demo-tag hot">{trace.model.typeName}</span>
          <span className="demo-status">readable now</span>
        </header>
        <div className="demo-members">
          {rows.map((row, index) => {
            const text = valueText(row);
            return (
              <div key={row.path} className="demo-member" style={{ paddingLeft: row.depth * 18 }}>
                <span className="demo-key">{row.key}</span>
                {!row.container && (
                  <span className="demo-cell">
                    <span className="demo-val sizer">{final[index] ?? "nil"}</span>
                    {/* Keyed by its text, so each new value replays the flash. */}
                    <span
                      key={text ?? "nil"}
                      className={cx("demo-val", text === undefined && "unset", row.streaming && "streaming", `k-${row.kind}`)}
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
    </div>
  );
}
