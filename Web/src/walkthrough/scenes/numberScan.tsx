import { cx } from "../../lib/cx";
import { byteCells, hex, phaseOf } from "../lib/format";
import type { Phase } from "../lib/format";
import type { SceneContext, SceneFrame, SceneModule, SceneViewProps } from "../lib/scene";
import { mark } from "../lib/scene";
import { Bits, Stack, TableStrip, VectorOp, VectorRow } from "../parts";
import type { SceneOf } from "../types";
import { endLane, isVectorScan, plural } from "./numbers";
import "./numbers.css";

// Finding where a number token ends. A byte can be part of a number when its high nibble's table
// entry and its low nibble's share a bit; each bit is one class of byte. With fewer than sixteen
// bytes left in the chunk the same question is asked a byte at a time, with no table.

function frames(scene: SceneOf<"numberScan">): SceneFrame[] {
  const n = scene.numberScan;
  const count = n.end - n.from;
  const vector = isVectorScan(n);
  const result = [
    ...mark(scene, n.from, n.end, "cursor"),
    ...mark(scene, n.end, n.end + 1, "next")
  ];
  const found = n.cut
    ? `${plural(count, "byte")} can be part of a number, and then the chunk ends.`
    : `${plural(count, "byte")} belong${count === 1 ? "s" : ""} to the run. The next one cannot be part of a number.`;
  const window = mark(scene, n.from, Math.min(n.from + n.lanes.length, n.to), "window");
  const out: SceneFrame[] = vector
    ? [
        { op: "ldr", note: "Sixteen bytes are loaded from the cursor.", marks: window },
        { op: "tbl", note: "Each byte's high nibble looks up the classes of number byte it allows.", marks: window },
        { op: "tbl", note: "Its low nibble looks up a second table the same way.", marks: window },
        { op: "cmtst", note: "A byte can be part of a number when its two entries share a bit.", marks: window },
        { op: "first miss", note: found, marks: result }
      ]
    : [
        {
          op: "cmp",
          note: `Fewer than sixteen bytes are left in the chunk, so they are tested one at a time. ${found}`,
          marks: result
        }
      ];
  if (n.cut) {
    out.push({
      op: "appendToBuffer",
      note: "The token may continue in the next chunk, so its bytes are copied into the parser's buffer.",
      marks: result
    });
  }
  return out;
}

function ClassRow({ op, note, values, labels, phase }: { op: string; note: string; values: number[]; labels: string[]; phase: Phase }) {
  return (
    <div className={`vec-row ${phase}`}>
      <div className="vec-gutter">
        <span className="vec-op">{op}</span>
        <span className="vec-note">{note}</span>
      </div>
      <div className="vec-lanes">
        {values.map((value, i) => (
          <div
            key={`${phase}-${i}`}
            className={cx("vec-lane wt-class-lane", phase === "future" && "ghost")}
            style={{ animationDelay: `${i * 16}ms` }}
          >
            {phase === "future" ? <span className="v">·</span> : <Bits value={value} labels={labels} />}
          </div>
        ))}
      </div>
    </div>
  );
}

function BufferRow({ bytes, phase }: { bytes: number[]; phase: Phase }) {
  return (
    <>
      <VectorOp symbol="↓" label="copied" phase={phase} />
      <VectorRow op="buffer" note="kept by the parser" cells={byteCells(bytes).map((cell) => ({ ...cell, on: true }))} phase={phase} />
    </>
  );
}

function View({ scene, frame, context }: SceneViewProps<"numberScan">) {
  const n = scene.numberScan;
  const vector = isVectorScan(n);
  const stop = endLane(n);
  const inRun = (lane: number) => stop === -1 || lane < stop;
  const buffer = bufferAfter(context);
  if (!vector) {
    const live = n.lanes.filter((lane) => lane.live);
    return (
      <Stack label="Number run">
        <VectorRow
          op="bytes"
          note={`${live.length} left in chunk`}
          cells={byteCells(live.map((lane) => lane.byte)).map((cell, i) => ({
            ...cell,
            on: inRun(i),
            marked: i === stop,
            // Bytes past the one that ended the run were not tested.
            dim: stop !== -1 && i > stop
          }))}
          phase={phaseOf(0, frame)}
        />
        {n.cut && <BufferRow bytes={buffer} phase={phaseOf(1, frame)} />}
      </Stack>
    );
  }
  const labels = n.tables[0].bitLabels;
  const touched = (table: number) => new Set(n.lanes.map((lane) => lane.indices[table]));
  return (
    <Stack label="Number run">
      <div className="wt-nscan">
        <VectorRow op="ldr" note="input" cells={byteCells(n.lanes.map((lane) => lane.byte))} phase={phaseOf(0, frame)} />
        {n.tables.map((table, t) => {
          const phase = phaseOf(t + 1, frame);
          return (
            <div key={table.name} className="wt-nscan-half">
              <VectorRow
                op={t === 0 ? "ushr 4" : "and 0x0F"}
                note={table.name}
                cells={n.lanes.map((lane) => ({ text: lane.indices[t].toString(16).toUpperCase() }))}
                phase={phase}
              />
              <TableStrip table={table} format="bits" touched={frame > t ? touched(t) : undefined} dim={frame <= t} />
              <ClassRow op="tbl" note="classes" values={n.lanes.map((lane) => lane.values[t])} labels={labels} phase={phase} />
            </div>
          );
        })}
        <VectorOp symbol="&" label="any bit in common" phase={phaseOf(3, frame)} />
        <VectorRow
          op="cmtst"
          note="number byte"
          kind="mask"
          cells={n.lanes.map((lane, i) => ({
            text: lane.hit ? "FF" : "00",
            on: lane.hit,
            marked: frame >= 4 && i === stop,
            dim: frame >= 4 && stop !== -1 && i > stop,
            title: `0x${hex(lane.byte)}`
          }))}
          phase={phaseOf(3, frame)}
        />
        {n.cut && <BufferRow bytes={buffer} phase={phaseOf(5, frame)} />}
        <p className="wt-class-legend">
          bits, left to right:
          {labels.map((label) => (
            <code key={label}>{label}</code>
          ))}
        </p>
      </div>
    </Stack>
  );
}

/** The parser's buffer once this step's chunk had been parsed, as recorded. */
function bufferAfter(context: SceneContext): number[] {
  return context.trace.chunks[context.step.chunk]?.after.buffer ?? [];
}

export const numberScan: SceneModule<"numberScan"> = { title: () => "number run", frames, View };
