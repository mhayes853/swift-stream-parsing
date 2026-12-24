import type { CSSProperties, ReactNode } from "react";
import { cx } from "../../lib/cx";
import { phaseOf } from "../lib/format";
import type { Phase } from "../lib/format";
import type { SceneFrame, SceneModule, SceneViewProps } from "../lib/scene";
import { Stack, Value, VectorOp } from "../parts";
import type { Conversion, EiselLemire, Exact, SceneOf } from "../types";
import type { EiselFrame, Tone } from "./numbers";
import {
  bitsOf, doubleFields, doubleTones, eiselTimeline, exactDeclined, EXPONENT_BIAS, magnitudeTones, parseWord, plural,
  productTones, roundedTones, shortHex, testedBits, timeline, tones, wideTone
} from "./numbers";
import { Flags } from "./numberWalk";
import "./numbers.css";

// Turning a magnitude and a power of ten into the member's stored value. An integer is the
// magnitude with its sign. A double is one exact multiply or divide when both halves are exact,
// and Eisel-Lemire when they are not: a 64-bit multiply by a tabulated power of ten, whose top
// bits are the mantissa.

const plain = (op: string, note: string): SceneFrame => ({ op, note, marks: [] });

// MARK: Bit strips

/**
 * A 64-bit word, one cell per bit, bit 63 on the left, so that strips stacked in a scene share
 * their columns. `slide` is how many columns to the right of its own the bits came from, which is
 * where they start from when the strip is computed.
 */
function BitStrip({
  op,
  note,
  word,
  tone,
  phase,
  slide = 0,
  epoch = 0,
  children
}: {
  op: string;
  note: string;
  word: string;
  tone: Tone[];
  phase: Phase;
  slide?: number;
  epoch?: number;
  children?: ReactNode;
}) {
  const future = phase === "future";
  return (
    <div className={`vec-row ${phase}`}>
      <div className="vec-gutter">
        <span className="vec-op">{op}</span>
        <span className="vec-note">{note}</span>
      </div>
      <div className="wt-strip-body">
        <div
          className={cx("wt-strip", phase === "now" && (slide === 0 ? "deal" : "slide"), epoch > 0 && "changed")}
          key={`${phase === "now"}-${epoch}`}
          style={{ "--slide": slide } as CSSProperties}
          role="img"
          aria-label={future ? `${note}, not computed yet` : `${note}: ${word} in binary`}
        >
          {bitsOf(parseWord(word)).map((bit, i) => (
            <i key={i} className={future ? "ghost" : cx(`t-${tone[i]}`, bit === 1 && "set")} title={future ? undefined : `bit ${63 - i}`}>
              {future ? "" : bit}
            </i>
          ))}
        </div>
        <div className="wt-strip-caption">{future ? " " : children}</div>
      </div>
    </div>
  );
}

function Key({ tone, children }: { tone: Tone; children: ReactNode }) {
  return (
    <span className="wt-key">
      <i className={`t-${tone} set`} aria-hidden="true" />
      {children}
    </span>
  );
}

function DoubleStrip({ op, bits, phase }: { op: string; bits: string; phase: Phase }) {
  const fields = doubleFields(bits);
  return (
    <BitStrip op={op} note="Double" word={bits} tone={doubleTones} phase={phase}>
      <Key tone="sign">sign {fields.sign}</Key>
      <Key tone="exponent">exponent {fields.biasedExponent}</Key>
      <Key tone="mantissa">mantissa 0x{fields.mantissa.toString(16).toUpperCase().padStart(13, "0")}</Key>
    </BitStrip>
  );
}

function Stored({ c, phase }: { c: Conversion; phase: Phase }) {
  return (
    <div className={cx("wt-stored", phase)}>
      <span className="wt-stored-member">{c.member}</span>
      <span aria-hidden="true">=</span>
      <strong>{phase === "future" ? "·" : c.stored}</strong>
    </div>
  );
}

// MARK: Int

function intFrames(c: Conversion): SceneFrame[] {
  return [
    plain("streamParseIntExact", "No fraction, exponent or overflow flag is set, and the magnitude fits in an Int."),
    plain("str", `${c.info.negative ? "The magnitude is negated" : "The magnitude"}${c.info.negative ? " and" : " is"} stored in ${c.member}.`)
  ];
}

function IntView({ c, frame }: { c: Conversion; frame: number }) {
  return (
    <>
      <div className="wt-values">
        <Value label="magnitude" phase={phaseOf(0, frame)}>{c.info.magnitude}</Value>
        <Value label="exponent" phase={phaseOf(0, frame)}>{c.info.exponent}</Value>
        <Flags info={c.info} phase={phaseOf(0, frame)} />
      </div>
      <Stored c={c} phase={phaseOf(1, frame)} />
    </>
  );
}

// MARK: Exact

type ExactFrame = "significand" | "scale" | "divide" | "fields";

function exactTimeline(x: Exact) {
  return timeline<ExactFrame>(x.power === 0 ? ["significand", "fields"] : ["significand", "scale", "divide", "fields"]);
}

function exactFrames(c: Conversion, x: Exact): SceneFrame[] {
  const all: Record<ExactFrame, SceneFrame> = {
    significand: plain("ucvtf", "The magnitude is at most 2^53, so it converts to a Double with no rounding."),
    scale: plain("ldr", `10^${x.power} is read from a table. Powers of ten up to 10^22 are exact in a Double.`),
    divide: plain(
      x.divides ? "fdiv" : "fmul",
      `Both operands are exact, so one ${x.divides ? "divide" : "multiply"} rounds once and gives the nearest Double.`
    ),
    fields: plain("str", `The result is stored in ${c.member}.`)
  };
  return exactTimeline(x).names.map((name) => all[name]);
}

function ExactView({ c, x, frame }: { c: Conversion; x: Exact; frame: number }) {
  const time = exactTimeline(x);
  return (
    <>
      <BitStrip
        op="magnitude"
        note="at most 2^53"
        word={c.info.magnitude}
        tone={tones((bit) => (bit > 53 ? "off" : "sig"))}
        phase={time.phase("significand", frame)}
      >
        {c.info.magnitude}
      </BitStrip>
      {x.power !== 0 && (
        <div className="wt-equation">
          <span>{x.significand}</span>
          <b className={time.phase("divide", frame)}>{x.divides ? "÷" : "×"}</b>
          <span className={time.phase("scale", frame)}>{time.reached("scale", frame) ? x.scale : "·"}</span>
        </div>
      )}
      {c.storedBits && <DoubleStrip op={x.power === 0 ? "ucvtf" : x.divides ? "fdiv" : "fmul"} bits={c.storedBits} phase={time.phase(x.power === 0 ? "fields" : "divide", frame)} />}
      <Stored c={c} phase={time.phase("fields", frame)} />
    </>
  );
}

// MARK: Eisel-Lemire

function eiselFrames(c: Conversion, e: EiselLemire): SceneFrame[] {
  const tested = testedBits(e);
  const declined =
    exactDeclined(c.info) === "magnitude"
      ? "The magnitude is over 2^53, so a Double cannot hold it exactly"
      : `10^${Math.abs(e.exponent)} is not exact in a Double`;
  const all: Record<EiselFrame, SceneFrame> = {
    magnitude: plain("streamEiselLemire", `${declined}. It stays a 64-bit integer, still to be scaled by 10^${e.exponent}.`),
    clz: plain("clz", `The magnitude has ${plural(e.leadingZeros, "leading zero")}.`),
    lsl: plain("lsl", `Shifting left by ${e.leadingZeros} puts its first 1 in bit 63.`),
    table: plain("ldr", `The table holds the top 128 bits of 10^${e.exponent} as two words. The high word is loaded.`),
    multiply: plain("umulh", "The magnitude times the table's high word is 128 bits. The leading bits are in the high half."),
    test: plain(
      "tst",
      e.secondMultiply
        ? `The high half's low ${tested} bits are all 1, so the part of the power left out could carry through them.`
        : `The high half's low ${tested} bits are not all 1, so the part of the power left out cannot carry past them. One multiply is enough.`
    ),
    second: plain("umulh", "The table's low word is multiplied too, and its high half is added to the product."),
    shift: plain("lsr", `Shifting right by ${e.shift} keeps the top bits: a leading 1, 52 mantissa bits and one to round with.`),
    round: plain(
      "add",
      (e.roundBit === 1
        ? "The last bit is 1, so one is added; then it is shifted out."
        : "The last bit is 0, so nothing is added, and it is shifted out.") +
        (e.carried ? " The addition carried into a new top bit, so the exponent goes up by one." : "")
    ),
    power: plain(
      "power2",
      `The exponent comes from the power of ten and the ${plural(e.leadingZeros, "place")} shifted. It is stored with ${EXPONENT_BIAS} added.`
    ),
    fields: plain(
      "orr",
      "Sign, exponent and mantissa are joined. The leading 1 is dropped because a Double implies it."
    )
  };
  return eiselTimeline(e).names.map((name) => all[name]);
}

function EiselView({ c, e, frame }: { c: Conversion; e: EiselLemire; frame: number }) {
  const time = eiselTimeline(e);
  const phase = (name: EiselFrame) => time.phase(name, frame);
  const reached = (name: EiselFrame) => time.reached(name, frame);
  const tested = testedBits(e);
  const high = reached("second") ? e.productHigh : e.firstHigh;
  const low = reached("second") ? e.productLow : e.firstLow;
  const lowBits = bitsOf(parseWord(e.firstHigh)).slice(64 - tested).join("");
  return (
    <>
      <div className="wt-equation">
        <span>{e.magnitude}</span>
        <b>×</b>
        <span>
          10<sup>{e.exponent}</sup>
        </span>
      </div>
      <div className="wt-strip-scale" aria-hidden="true">
        <span>bit 63</span>
        <span>52</span>
        <span>0</span>
      </div>
      <BitStrip op={reached("clz") ? "clz" : "mov"} note="magnitude" word={e.magnitude} tone={magnitudeTones(e, reached("clz"))} phase={phase("magnitude")}>
        {reached("clz") && <Key tone="lead">{plural(e.leadingZeros, "leading zero")}</Key>}
      </BitStrip>
      <VectorOp symbol="<<" label={String(e.leadingZeros)} phase={phase("lsl")} />
      <BitStrip op="lsl" note="normalized" word={e.normalized} tone={tones(() => "sig")} phase={phase("lsl")} slide={e.leadingZeros}>
        <code>{e.normalized}</code>
      </BitStrip>
      <VectorOp symbol="×" label={`10^${e.exponent}, from the table`} phase={phase("table")} />
      <div className="wt-values wt-num-values wt-table-row">
        <Value label="table index" phase={phase("table")}>{e.tableIndex}</Value>
        <Value label="high word" phase={phase("table")}>{e.tableHigh}</Value>
        <div className={cx(!e.secondMultiply && reached("test") && "wt-unused")}>
          <Value
            label={!reached("test") ? "low word" : e.secondMultiply ? "low word, multiplied too" : "low word, not needed"}
            phase={phase("table")}
          >
            {e.tableLow}
          </Value>
        </div>
      </div>
      <BitStrip
        op="umulh"
        note="product, high"
        word={high}
        tone={productTones(e, reached("shift") ? "kept" : reached("test") ? "tested" : "product")}
        phase={phase("multiply")}
        epoch={reached("second") ? 1 : 0}
      >
        <span>
          low half <code>{low}</code>
        </span>
        {reached("test") && (
          <span>
            low {tested} bits{" "}
            <code className={cx("wt-tested", phase("test") === "now" && "now")}>{lowBits}</code>{" "}
            {e.secondMultiply ? "all 1" : "not all 1"}
          </span>
        )}
      </BitStrip>
      <VectorOp symbol=">>" label={String(e.shift)} phase={phase("shift")} />
      <BitStrip op="lsr" note="top bits" word={e.mantissaWide} tone={tones(wideTone)} phase={phase("shift")} slide={-e.shift}>
        <Key tone="one">leading 1</Key>
        <Key tone="mantissa">52 bits</Key>
        <Key tone="round">round bit {e.roundBit}</Key>
      </BitStrip>
      <VectorOp symbol="+" label={`${e.roundBit}, then >> 1`} phase={phase("round")} />
      <BitStrip op="add · lsr" note="rounded" word={e.mantissaRounded} tone={roundedTones(e)} phase={phase("round")} slide={-1}>
        <code>{shortHex(e.mantissaRounded)}</code>
        {e.carried && <span>carried</span>}
      </BitStrip>
      <div className="wt-values wt-num-values wt-power">
        <Value label="exponent" phase={phase("power")}>
          {e.biasedExponent - EXPONENT_BIAS} + {EXPONENT_BIAS} = {e.biasedExponent}
        </Value>
      </div>
      <DoubleStrip op="orr" bits={e.bits} phase={phase("fields")} />
      <Stored c={c} phase={phase("fields")} />
    </>
  );
}

// MARK: The scene

function frames(scene: SceneOf<"conversion">): SceneFrame[] {
  const c = scene.conversion;
  if (c.eiselLemire) return eiselFrames(c, c.eiselLemire);
  if (c.exact) return exactFrames(c, c.exact);
  return intFrames(c);
}

function View({ scene, frame }: SceneViewProps<"conversion">) {
  const c = scene.conversion;
  if (c.eiselLemire) {
    return (
      <Stack label="Eisel-Lemire">
        <EiselView c={c} e={c.eiselLemire} frame={frame} />
      </Stack>
    );
  }
  if (c.exact) {
    return (
      <Stack label="Exact conversion">
        <ExactView c={c} x={c.exact} frame={frame} />
      </Stack>
    );
  }
  return (
    <Stack label="Integer conversion">
      <IntView c={c} frame={frame} />
    </Stack>
  );
}

const TITLES: Record<Conversion["tier"], string> = {
  int: "convert to Int",
  exact: "exact Double",
  eiselLemire: "Eisel-Lemire"
};

export const conversion: SceneModule<"conversion"> = {
  title: (scene) => TITLES[scene.conversion.tier],
  frames,
  View
};
