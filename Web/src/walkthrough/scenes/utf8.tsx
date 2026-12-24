import { cx } from "../../lib/cx";
import type { Cell, Phase } from "../lib/format";
import { byteCells, hex, phaseOf, utf8Glyphs } from "../lib/format";
import type { SceneContext, SceneFrame, SceneModule } from "../lib/scene";
import { mark } from "../lib/scene";
import { Stack, TableStrip, Value, VectorOp, VectorRow } from "../parts";
import type { SceneOf, UTF8, UTF8Lane } from "../types";
import { focusLane, heldBytes, plural } from "./strings";
import "./strings.css";

// Keiser and Lemire's lookup validator. Three nibbles of two adjacent bytes each select the error
// classes they allow; a class all three name is present. The third and fourth bytes of a character
// come out of that as "two continuations", which is right exactly where a longer lead asked for one.

const AND = 5;
const MUST = 6;
const LAST = 7;

function frames(scene: SceneOf<"utf8">, context: SceneContext): SceneFrame[] {
  const u = scene.utf8;
  const window = mark(scene, u.from, u.from + u.length, "window");
  const held = heldBytes(scene, context.step.scenes);
  const focus = u.lanes[focusLane(u)];
  const survivors = u.tables[0].bitLabels.filter((_, bit) => (focus.special >> bit) & 1);
  const clean = u.lanes.every((lane) => lane.error === 0);
  const load =
    held > 0
      ? `The chunk cut a character, so its first ${plural(held, "byte")} ${held === 1 ? "is" : "are"} held back and the rest of the run is checked. ${plural(u.length, "byte")} loaded; the other lanes are zero.`
      : u.length < 16
        ? `The run holds a non-ASCII byte, so it is checked. ${plural(u.length, "byte")} loaded; the other lanes are zero.`
        : "The run holds a non-ASCII byte, so it is checked. Its first sixteen bytes are loaded.";
  return [
    { op: "ldr", note: load, marks: window },
    { op: "ext", note: "The same bytes, moved up one lane: each lane now has the byte before its own.", marks: window },
    { op: "tbl", note: "The high nibble of the previous byte selects the error classes it allows.", marks: window },
    { op: "tbl", note: "The low nibble of the previous byte selects a second set.", marks: window },
    { op: "tbl", note: "The high nibble of the byte itself selects a third.", marks: window },
    {
      op: "and",
      note:
        survivors.length > 0
          ? `A class is present only where all three tables name it. Lane ${focus.lane} keeps ${survivors.map((s) => `"${s}"`).join(" and ")}.`
          : `A class is present only where all three tables name it. Lane ${focus.lane} keeps none.`,
      marks: window
    },
    {
      op: "uqsub",
      note: "A lead of a character of three or more bytes, two back, or of four, three back, sets the top bit: this byte must be a continuation.",
      marks: window
    },
    {
      op: "eor",
      note: clean
        ? `The two rows agree in every lane, so the block has no error. ${u.valid ? "The run is valid UTF-8." : "The run is not valid UTF-8."}`
        : "The two rows differ in a lane, so the run is not valid UTF-8.",
      marks: mark(scene, u.from, u.from + u.length, "cursor")
    }
  ];
}

/** A row of the bytes, coloured by what each one is to a character: a lead or a continuation. */
function characterCells(bytes: number[], glyphs: string[], live: (lane: number) => boolean): Cell[] {
  return byteCells(bytes, { live }).map((cell, i) => ({
    ...cell,
    text: glyphs[i],
    on: bytes[i] >= 0x80,
    tone: bytes[i] >= 0xc0 ? "var(--series-7)" : "var(--series-1)"
  }));
}

/** One lane's AND, a class at a time: a class is present when all three tables name it. */
function Classes({ lane, labels, phase }: { lane: UTF8Lane; labels: string[]; phase: Phase }) {
  const shown = phase !== "future";
  return (
    <div className={cx("wt-classes", phase)}>
      <div className="vec-gutter">
        <span className="vec-op">lane {lane.lane}</span>
        <span className="vec-note">by error class</span>
      </div>
      <ul>
        {labels.map((label, bit) => {
          const present = ((lane.special >> bit) & 1) === 1;
          return (
            <li key={label} className={cx(shown && present && "present")}>
              <span className="wt-class-bits" aria-hidden="true">
                {lane.values.map((value, table) => (
                  <i key={table} className={cx(shown && ((value >> bit) & 1) === 1 && "on")} />
                ))}
              </span>
              <span>{label}</span>
            </li>
          );
        })}
      </ul>
    </div>
  );
}

const short = ["prev >> 4", "prev & 0x0F", "byte >> 4"];

function Lookup({ utf8, table, frame, focus }: { utf8: UTF8; table: number; frame: number; focus: number }) {
  const at = 2 + table;
  const reached = frame >= at;
  return (
    <>
      <TableStrip
        table={utf8.tables[table]}
        touched={reached ? new Set(utf8.lanes.map((lane) => lane.indices[table])) : undefined}
        active={reached ? utf8.lanes[focus].indices[table] : undefined}
        dim={!reached}
      />
      <VectorRow
        op="tbl"
        note={short[table]}
        cells={utf8.lanes.map((lane) => ({ text: hex(lane.values[table]), dim: !lane.live, marked: frame >= AND && lane.lane === focus }))}
        phase={phaseOf(at, frame)}
      />
    </>
  );
}

function View({ scene, frame }: { scene: SceneOf<"utf8">; frame: number }) {
  const u = scene.utf8;
  const live = (lane: number) => u.lanes[lane].live;
  const bytes = u.lanes.map((lane) => lane.byte);
  const glyphs = utf8Glyphs(bytes.slice(0, u.length)).concat(bytes.slice(u.length).map(() => "0"));
  // Lane n of a shifted view is lane n - k of the input; the lanes it ran off the start of are zero.
  const shifted = (k: number, of: (lane: UTF8Lane) => number) =>
    characterCells(u.lanes.map(of), u.lanes.map((_, i) => (i < k ? "0" : glyphs[i - k])), live);
  const focus = focusLane(u);
  return (
    <Stack label="UTF-8 validation">
      <div className="wt-strings">
        <VectorRow op="ldr" note="byte" cells={characterCells(bytes, glyphs, live)} phase={phaseOf(0, frame)} />
        <VectorRow op="ext" note="previous" cells={shifted(1, (lane) => lane.previous1)} phase={phaseOf(1, frame)} />
        {u.tables.map((table, i) => (
          <Lookup key={table.name} utf8={u} table={i} frame={frame} focus={focus} />
        ))}
        <VectorOp symbol="&" label="all three" phase={phaseOf(AND, frame)} />
        <VectorRow
          op="and"
          note="error classes"
          cells={u.lanes.map((lane) => ({
            text: hex(lane.special),
            on: lane.special !== 0,
            tone: "var(--series-2)",
            dim: !lane.live,
            marked: frame >= AND && lane.lane === focus
          }))}
          phase={phaseOf(AND, frame)}
        />
        <Classes lane={u.lanes[focus]} labels={u.tables[0].bitLabels} phase={phaseOf(AND, frame)} />
        <VectorRow op="ext" note="two back" cells={shifted(2, (lane) => lane.previous2)} phase={phaseOf(MUST, frame)} />
        <VectorRow op="ext" note="three back" cells={shifted(3, (lane) => lane.previous3)} phase={phaseOf(MUST, frame)} />
        <VectorRow
          op="uqsub"
          note="must continue"
          cells={u.lanes.map((lane) => ({ text: hex(lane.mustContinue), on: lane.mustContinue !== 0, tone: "var(--series-2)", dim: !lane.live }))}
          phase={phaseOf(MUST, frame)}
        />
        <VectorOp symbol="^" label="error classes" phase={phaseOf(LAST, frame)} />
        <VectorRow
          op="eor"
          note="errors"
          cells={u.lanes.map((lane) => ({
            text: hex(lane.error),
            on: lane.error !== 0,
            tone: "var(--critical)",
            dim: !lane.live
          }))}
          phase={phaseOf(LAST, frame)}
        />
        <div className="wt-run-result">
          <Value label="run" phase={phaseOf(LAST, frame)}>{u.valid ? "valid" : "invalid"}</Value>
        </div>
      </div>
    </Stack>
  );
}

export const utf8: SceneModule<"utf8"> = { title: () => "streamValidateUTF8", frames, View };
