import { useMemo } from "react";
import type { CSSProperties } from "react";
import { cx } from "../lib/cx";
import type { PanelState } from "./lib/describe";
import { callLog, callText, valueRows, valueText } from "./lib/describe";
import { FeedIcon } from "./icons";
import { ContainerBits } from "./parts";
import type { Step, Storage, WalkthroughTrace } from "./types";

/** Every state the recording passes through, in the order it first appears. Read off the trace
 *  rather than listed here, so a state the parser gains shows up without an edit. */
export function statesOf(trace: WalkthroughTrace): string[] {
  const seen: string[] = [];
  for (const step of trace.steps) {
    for (const state of [step.stateBefore, step.stateAfter]) {
      if (!seen.includes(state)) seen.push(state);
    }
  }
  return seen;
}

export function ParserPanel({ trace, shown }: { trace: WalkthroughTrace; shown: PanelState }) {
  const states = useMemo(() => statesOf(trace), [trace]);
  return (
    <section className="wt-panel" aria-label="Parser">
      <h3>
        Parser <span>what it holds between bytes</span>
      </h3>
      <div className="wt-states" aria-label={`state ${shown.state}`}>
        {states.map((state) => (
          <span key={state} className={cx("wt-state", state === shown.state && "on", state === shown.was && "was")}>
            {state}
          </span>
        ))}
      </div>
      <div className="wt-panel-row">
        <span className="wt-dim">depth {shown.depth}</span>
        <ContainerBits containers={shown.containers} />
      </div>
    </section>
  );
}

/** How many of the sink's calls stay on screen. */
const LOG = 4;

/** What comes out of the parse: the calls the sink received, and the value they have built. */
export function Output({ trace, step, shown }: { trace: WalkthroughTrace; step: Step; shown: PanelState }) {
  const wrote = shown.made && step.calls.some((call) => call.wrote !== undefined);
  return (
    <div className="wt-output">
      <SinkPanel trace={trace} step={step} shown={shown} />
      <span className={cx("wt-feed", wrote && "on")} aria-hidden="true">
        <FeedIcon />
      </span>
      <ValuePanel trace={trace} step={step} shown={shown} />
    </div>
  );
}

export function SinkPanel({ trace, step, shown }: { trace: WalkthroughTrace; step: Step; shown: PanelState }) {
  const log = callLog(trace, step, shown.made, LOG);
  return (
    <section className={cx("wt-panel sink", log[0]?.now && "live")} aria-label="Sink">
      <h3>
        Sink calls <span>{log[0]?.now ? "called in this step" : "no call in this step"}</span>
      </h3>
      <ol className="wt-calls">
        {log.map(({ step: made, call, now }, i) => (
          <li key={`${made}-${call.method}`} className={cx(now && "now")} style={{ "--age": i } as CSSProperties}>
            <code title={callText(call)}>{callText(call)}</code>
            {call.disposition && <span className={`wt-tag ${call.disposition}`}>{call.disposition}</span>}
            {call.wrote && <span className="wt-wrote">→ {call.wrote}</span>}
          </li>
        ))}
        {log.length === 0 && <li className="none">Nothing has been called yet</li>}
      </ol>
      <div className="wt-frames" aria-label="Frame stack">
        <span className="wt-frames-label">Frames</span>
        {shown.frames.length === 0 && <span className="wt-frame empty">no frame</span>}
        {shown.frames.map((frame, i) => (
          <span key={i} className={cx("wt-frame", i === shown.frames.length - 1 && "top")}>
            {frame.schema}
            {frame.pending && <em>.{frame.pending}</em>}
          </span>
        ))}
      </div>
    </section>
  );
}

function StorageBar({ storage, inlineCapacity }: { storage: Storage; inlineCapacity: number }) {
  const capacity = storage.inline ? inlineCapacity : storage.tailCapacity;
  const used = storage.inline ? storage.inlineCount : storage.tailCount;
  return (
    // Keyed by where the bytes live, so the move out of inline storage replays the pulse.
    <div key={String(storage.inline)} className="wt-storage">
      <span className="wt-storage-track">
        <span className="wt-storage-fill" style={{ width: `${capacity === 0 ? 0 : (100 * used) / capacity}%` }} />
      </span>
      <span className="wt-storage-label">
        {storage.utf8Count} B · {storage.inline ? `inline, ${inlineCapacity} B in the value` : `one block of ${storage.tailCapacity} B`}
      </span>
    </div>
  );
}

/** The value as one tile a member. A tile is the size of what its member ends as, so nothing moves
 *  as the value fills in. */
export function ValuePanel({ trace, step, shown }: { trace: WalkthroughTrace; step: Step; shown: PanelState }) {
  const { members, typeName, inlineStringCapacity } = trace.model;
  const rows = valueRows(members, shown.value).filter((row) => !row.container);
  const final = useMemo(() => {
    const ends = valueRows(members, trace.steps[trace.steps.length - 1].value);
    return new Map(ends.map((row) => [row.path, valueText(row) ?? "nil"]));
  }, [trace, members]);
  const stored = useMemo(() => new Set(trace.steps.map((each) => each.storage?.member)), [trace]);
  return (
    <section className={cx("wt-panel value", rows.some((row) => row.changed) && "live")} aria-label="Value">
      <h3>
        {typeName} <span>readable now</span>
      </h3>
      <div className="wt-fields">
        {rows.map((row) => {
          const text = valueText(row);
          const end = final.get(row.path) ?? "nil";
          return (
            <div
              key={row.path}
              className={cx("wt-field", text !== undefined && "set", row.changed && "chg")}
              style={{ "--len": Math.min(end.length, 44) } as CSSProperties}
            >
              <span className="wt-field-key">{row.path}</span>
              <span className="wt-field-slot" data-final={end}>
                {/* Keyed by the step when it changed, so the same member written twice pulses twice. */}
                <span
                  key={row.changed ? step.index : "still"}
                  className={cx("wt-field-value", `k-${row.kind}`, text === undefined && "unset", row.streaming && "streaming")}
                >
                  {text ?? "nil"}
                </span>
              </span>
              {row.path === shown.storage?.member ? (
                <StorageBar storage={shown.storage} inlineCapacity={inlineStringCapacity} />
              ) : (
                stored.has(row.path) && <div className="wt-storage empty" />
              )}
            </div>
          );
        })}
      </div>
    </section>
  );
}
