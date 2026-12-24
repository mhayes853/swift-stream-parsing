import { useMemo } from "react";
import { cx } from "../lib/cx";
import type { PanelState } from "./lib/describe";
import { callText, valueRows, valueText } from "./lib/describe";
import { Swap } from "./Swap";
import type { Direction } from "./lib/swap";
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

export function SinkPanel({
  step,
  shown,
  swap
}: {
  step: Step;
  shown: PanelState;
  swap: { direction: Direction; ms: number };
}) {
  return (
    <section className="wt-panel sink" aria-label="Sink">
      <h3>
        Sink <span>calls made in this step</span>
      </h3>
      <Swap id={`${step.index}`} {...swap}>
        <ol className="wt-calls">
          {step.calls.length === 0 && <li className="none">no call</li>}
          {step.calls.map((call, i) => (
            // A call the step has not reached yet keeps its row, so the panel does not jump when it
            // is made.
            <li key={`${step.index}-${i}-${shown.made}`} className={cx(!shown.made && "future")}>
              <code>{callText(call)}</code>
              {call.disposition && <span className={`wt-tag ${call.disposition}`}>{call.disposition}</span>}
              {call.wrote && <span className="wt-wrote">→ {call.wrote}</span>}
            </li>
          ))}
        </ol>
      </Swap>
      <div className="wt-frames" aria-label="Frame stack">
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

export function ValuePanel({ trace, step, shown }: { trace: WalkthroughTrace; step: Step; shown: PanelState }) {
  const rows = valueRows(trace.model.members, shown.value);
  return (
    <section className="wt-panel value" aria-label="Value">
      <h3>
        Value <span>readable now</span>
      </h3>
      <div className="wt-value-tree">
        <div className="wt-member head">
          <span className="wt-member-key">{trace.model.typeName}</span>
        </div>
        {rows.map((row) => {
          const text = valueText(row);
          return (
            <div key={row.path} className="wt-member" style={{ paddingLeft: 14 + row.depth * 14 }}>
              <span className="wt-member-key">{row.key}</span>
              {!row.container && (
                // Keyed by the step when it changed, so the same member written twice pulses twice.
                <span
                  key={row.changed ? step.index : "still"}
                  className={cx("wt-member-value", text === undefined && "unset", row.changed && "chg", row.streaming && "streaming")}
                >
                  {text ?? "nil"}
                </span>
              )}
              {row.path === shown.storage?.member && <StorageBar storage={shown.storage} inlineCapacity={trace.model.inlineStringCapacity} />}
            </div>
          );
        })}
      </div>
    </section>
  );
}
