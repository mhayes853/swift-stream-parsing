import type { CSSProperties, ReactNode } from "react";
import { cx } from "../lib/cx";
import type { Cell, Phase } from "./lib/format";
import { hex } from "./lib/format";
import type { LookupTable } from "./types";

export function Stack({ children, label }: { children: ReactNode; label?: string }) {
  return (
    <div className="vec-stack" role="group" aria-label={label}>
      {children}
    </div>
  );
}

// `future` keeps its box without content to prevent reflow; in-place updates must bump `epoch`
// so React remounts lanes and triggers the change animation.
export function VectorRow({
  op,
  note,
  cells,
  kind = "bytes",
  phase = "past",
  epoch = 0
}: {
  op: string;
  note?: string;
  cells: Cell[];
  kind?: "bytes" | "mask";
  phase?: Phase;
  epoch?: number;
}) {
  const future = phase === "future";
  return (
    <div className={`vec-row ${phase}`}>
      <div className="vec-gutter">
        <span className="vec-op">{op}</span>
        {note && <span className="vec-note">{note}</span>}
      </div>
      <div className={`vec-lanes ${kind}`}>
        {cells.map((cell, i) => (
          <div
            key={`${phase}-${epoch}-${i}`}
            className={cx(
              "vec-lane",
              future && "ghost",
              !future && cell.on && "on",
              !future && cell.dim && "dim",
              !future && cell.marked && "marked",
              !future && cell.changed && "chg"
            )}
            style={
              {
                "--lane-delay": `${i * 8}ms`,
                ...(!future && cell.on && cell.tone
                  ? { background: `color-mix(in srgb, ${cell.tone} 30%, var(--surface-1))`, borderColor: cell.tone }
                  : {})
              } as CSSProperties
            }
            title={future ? undefined : cell.title}
          >
            <span className="v">{future ? "·" : cell.text}</span>
            {cell.sub !== undefined && <span className="s">{future ? "" : cell.sub}</span>}
          </div>
        ))}
      </div>
    </div>
  );
}

export function VectorOp({ symbol, label, phase = "past" }: { symbol: string; label: string; phase?: Phase }) {
  return (
    <div className={`vec-op-row ${phase}`}>
      <div className="vec-gutter" />
      <div className="vec-op-mark">
        <span className="sym">{symbol}</span>
        <span className="lbl">{label}</span>
      </div>
    </div>
  );
}

export function Bits({ value, labels }: { value: number; labels: string[] }) {
  return (
    <span className="bits" title={labels.map((l, i) => ((value >> i) & 1 ? `✓ ${l}` : `· ${l}`)).join("\n")}>
      {labels.map((label, i) => (
        <i key={label} className={(value >> i) & 1 ? "on" : ""} aria-label={label} />
      ))}
    </span>
  );
}

export function TableStrip({
  table,
  active,
  touched,
  dim,
  format = "hex"
}: {
  table: LookupTable;
  active?: number;
  touched?: Set<number>;
  dim?: boolean;
  format?: "hex" | "bits";
}) {
  return (
    <div className={cx("table-strip", dim && "dim")}>
      <div className="table-head">
        <strong>{table.name}</strong>
        <code>{table.indexedBy}</code>
      </div>
      <div className="table-cells">
        {table.entries.map((entry, i) => (
          <div
            key={i}
            className={cx("table-cell", i === active && "active", touched?.has(i) && "touched", entry === 0 && "empty")}
          >
            <span className="i">{i.toString(16).toUpperCase()}</span>
            {format === "bits" ? <Bits value={entry} labels={table.bitLabels} /> : <span className="e">{hex(entry)}</span>}
          </div>
        ))}
      </div>
    </div>
  );
}

export function StepNote({ op, children }: { op: string; children: ReactNode }) {
  return (
    <p className="step-note">
      <code>{op}</code>
      <span>{children}</span>
    </p>
  );
}

export function StatePill({ state, phase = "past" }: { state: string; phase?: Phase }) {
  return <span className={`state-pill ${phase}`}>{state}</span>;
}

export function ContainerBits({ containers, changed }: { containers: number[]; changed?: number }) {
  if (containers.length === 0) return <span className="container-bits empty">none open</span>;
  return (
    <span className="container-bits" aria-label={`${containers.length} open`}>
      {containers.map((bit, i) => (
        <i key={i} className={cx(bit === 1 ? "object" : "array", i === changed && "chg")} title={bit === 1 ? "object" : "array"}>
          {bit === 1 ? "{" : "["}
        </i>
      ))}
    </span>
  );
}

export function Value({
  label,
  children,
  phase = "past",
  wide
}: {
  label: string;
  children: ReactNode;
  phase?: Phase;
  wide?: boolean;
}) {
  return (
    <div className={cx("wt-value", phase, wide && "wide")}>
      <span className="wt-value-label">{label}</span>
      <span className="wt-value-body">{phase === "future" ? "·" : children}</span>
    </div>
  );
}
