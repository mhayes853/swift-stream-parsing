import { cx } from "../../lib/cx";
import { phaseOf } from "../lib/format";
import type { Phase } from "../lib/format";
import type { SceneFrame, SceneModule, SceneViewProps } from "../lib/scene";
import { mark } from "../lib/scene";
import { Stack, Value } from "../parts";
import type { NumberInfo, NumberSegment, SceneOf } from "../types";
import { flagsOf, plural, segmentOf, walkedInfo } from "./numbers";
import "./numbers.css";

// Every number the short integer kernel does not take. The grammar is the order of the segments,
// and the integer's and the fraction's digits go into one magnitude with no point in it.

const NAMES: Record<NumberSegment["role"], string> = {
  sign: "sign",
  integer: "integer",
  point: "point",
  fraction: "fraction",
  exponentMark: "e",
  exponentSign: "exponent sign",
  exponent: "exponent"
};

function note(segment: NumberSegment): string {
  switch (segment.role) {
    case "sign": return "A minus sign sets the negative flag.";
    case "integer": return `${plural(segment.length, "integer digit")}: the magnitude is ${segment.magnitudeAfter}.`;
    case "point": return "The point sets the fraction flag. It leaves the magnitude alone.";
    case "fraction":
      return `${plural(segment.length, "fraction digit")} ${segment.length === 1 ? "goes" : "go"} into the same magnitude, and each lowers the exponent by one.`;
    case "exponentMark": return "The e sets the exponent flag.";
    case "exponentSign": return "The exponent's sign is read.";
    case "exponent": return "The exponent's digits are read into a number of their own.";
  }
}

function frames(scene: SceneOf<"numberWalk">): SceneFrame[] {
  const w = scene.numberWalk;
  const first = w.segments[0].from;
  const digits = (role: NumberSegment["role"]) => role === "integer" || role === "fraction";
  return [
    ...w.segments.map((segment, i) => ({
      op: digits(segment.role) ? "streamAccumulateDigits" : `'${segment.text}'`,
      note:
        (i === 0 && w.fromBuffer ? "A chunk cut this token, so it is read from the parser's buffer. " : "") + note(segment),
      marks: mark(scene, segment.from, segment.from + segment.length, "cursor")
    })),
    {
      op: "NumberInfo",
      note: `The number is ${w.info.magnitude} × 10^${w.info.exponent}, with ${plural(w.info.digitCount, "digit")}.`,
      marks: mark(scene, first, first + w.text.length, "cursor")
    }
  ];
}

/** `NumberInfo`'s four flags, each drawn whether or not it is set. */
export function Flags({ info, phase }: { info: NumberInfo; phase: Phase }) {
  return (
    <div className={cx("wt-value", phase)}>
      <span className="wt-value-label">flags</span>
      <span className="wt-flags">
        {flagsOf(info).map((flag) => (
          <i key={flag.name} className={cx(phase !== "future" && flag.on && "on")} aria-label={`${flag.name} ${flag.on ? "set" : "clear"}`}>
            {flag.name}
          </i>
        ))}
      </span>
    </div>
  );
}

function View({ scene, frame }: SceneViewProps<"numberWalk">) {
  const w = scene.numberWalk;
  const owner = segmentOf(w);
  const last = w.segments.length;
  const columns = { gridTemplateColumns: `repeat(${w.text.length}, minmax(0, 28px))` };
  const reached = w.segments[Math.min(frame, last - 1)];
  return (
    <Stack label="Number walk">
      <div className="vec-row">
        <div className="vec-gutter">
          <span className="vec-op">{w.fromBuffer ? "buffer" : "token"}</span>
          <span className="vec-note">{w.text.length} bytes</span>
        </div>
        <div className="wt-walk" style={columns}>
          {[...w.text].map((character, i) => (
            <span key={i} className={cx("wt-walk-cell", owner[i] === frame && "now", owner[i] > frame && "ahead")}>
              {character}
            </span>
          ))}
        </div>
      </div>
      {w.segments.map((segment, s) => {
        const phase = phaseOf(s, frame);
        return (
          <div key={s} className={`vec-row ${phase}`}>
            <div className="vec-gutter">
              <span className="vec-op">{NAMES[segment.role]}</span>
            </div>
            <div className="wt-walk" style={columns}>
              {[...w.text].map((character, i) => (
                <span key={i} className={cx("wt-walk-slot", owner[i] === s && "own", owner[i] === s && `r-${segment.role}`)}>
                  {owner[i] === s && phase !== "future" ? character : ""}
                </span>
              ))}
            </div>
          </div>
        );
      })}
      <div className="wt-values wt-num-values">
        <div key={reached.magnitudeAfter} className="wt-magnitude">
          <Value label="magnitude">{reached.magnitudeAfter}</Value>
        </div>
        <Value label="exponent" phase={phaseOf(last, frame)}>{w.info.exponent}</Value>
        <Value label="digitCount" phase={phaseOf(last, frame)}>{w.info.digitCount}</Value>
        <Flags info={walkedInfo(w, frame + 1)} phase={frame === last ? "now" : "past"} />
      </div>
    </Stack>
  );
}

export const numberWalk: SceneModule<"numberWalk"> = { title: () => "emitGeneralNumber", frames, View };
