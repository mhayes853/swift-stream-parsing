import type { CSSProperties } from "react";
import { cx } from "../../lib/cx";
import type { Phase } from "../lib/format";
import { glyph, hex, phaseOf } from "../lib/format";
import type { SceneContext, SceneFrame, SceneModule } from "../lib/scene";
import { mark } from "../lib/scene";
import { Stack, Value } from "../parts";
import type { Escape, SceneOf } from "../types";
import { cutAt, digitAt, plural, splitByte } from "./strings";
import "./strings.css";

// One escape. A simple one is a table cell; `\u` is four hex digits, or eight for a character past
// U+FFFF, whose bits are then spread over one to four UTF-8 bytes.

const hex4 = (value: number) => value.toString(16).toUpperCase().padStart(4, "0");

/** The source, its digits, their values, the pair combined if there is one, and the encoding. */
const encodeFrame = (escape: Escape) => (escape.form === "surrogatePair" ? 4 : 3);

function frames(scene: SceneOf<"escape">, context: SceneContext): SceneFrame[] {
  const e = scene.escape;
  const length = e.source.length;
  const window = mark(scene, 0, length, "window");
  const resolved = [...mark(scene, 0, length, "cursor"), ...mark(scene, length, length + 1, "next")];
  const cut = cutAt(scene, context);
  if (e.form === "simple") {
    return [
      { op: "ldrb", note: `The byte after the backslash, 0x${hex(e.selector)}, says which escape this is.`, marks: window },
      {
        op: "streamDecodeSimpleEscape",
        note:
          e.decoded[0] === e.selector
            ? `Its cell in the escape table is 0x${hex(e.decoded[0])}: the byte stands for itself.`
            : `Its cell in the escape table is 0x${hex(e.decoded[0])}, the byte it stands for.`,
        marks: resolved
      }
    ];
  }
  const pair = e.form === "surrogatePair";
  const reader = e.fused ? "streamHexQuad" : "consumeUnicodeDigit";
  const where = e.fused
    ? "The whole escape is in the chunk, so each four digits are one 32-bit load."
    : cut !== undefined
      ? `A chunk ended after ${plural(cut, "byte")} of the escape, so its digits are taken one at a time.`
      : "The escape was cut by a chunk, so its digits are taken one at a time.";
  const out: SceneFrame[] = [
    { op: e.fused ? "ldr" : "ldrb", note: where, marks: window },
    { op: reader, note: "Each hex digit is four bits.", marks: window },
    {
      op: reader,
      note: pair
        ? `The digits make 0x${hex4(e.quads[0].value)} and 0x${hex4(e.quads[1].value)}, a high and a low surrogate.`
        : `The four digits make one number, ${e.scalar}.`,
      marks: window
    }
  ];
  if (pair) {
    out.push({
      op: e.fused ? "unicodeEscape" : reader,
      note: `Each surrogate carries ten bits. Joined and added to 0x10000 they are ${e.scalar}.`,
      marks: window
    });
  }
  out.push({
    op: "utf8Word",
    note:
      e.decoded.length === 1
        ? "The scalar is ASCII, so it is one byte."
        : `The scalar's bits are spread over ${e.decoded.length} UTF-8 bytes. The leading bits of each mark it as a lead or a continuation.`,
    marks: resolved
  });
  return out;
}

/** The escape as written, a column a byte, with each hex digit's bits under it. */
function Source({ escape, cut, frame }: { escape: Escape; cut: number | undefined; frame: number }) {
  const nibbles = phaseOf(1, frame);
  return (
    <div className="wt-esc-row">
      <div className="vec-gutter">
        <span className="vec-op">source</span>
        {cut !== undefined && <span className="vec-note">cut after {plural(cut, "byte")}</span>}
      </div>
      <div className="wt-esc-source" style={{ "--columns": escape.source.length } as CSSProperties}>
        {escape.source.map((byte, i) => {
          const at = digitAt(escape, i);
          return (
            <div key={i} className={cx("wt-esc-col", i === cut && "cut")}>
              <span className={cx("wt-esc-byte", (at || (escape.form === "simple" && i === 1)) && "read", frame === 0 && "now")}>
                <b>{glyph(byte)}</b>
                <small>{hex(byte)}</small>
              </span>
              {at && (
                <span className={cx("wt-esc-nibble", nibbles)}>
                  {nibbles === "future" ? "·" : escape.quads[at.quad].nibbles[at.digit].toString(2).padStart(4, "0")}
                </span>
              )}
            </div>
          );
        })}
      </div>
    </div>
  );
}

/** Ten bits from each surrogate, side by side as they are joined. */
function Pair({ escape, phase }: { escape: Escape; phase: Phase }) {
  return (
    <div className="wt-esc-row">
      <div className="vec-gutter">
        <span className="vec-op">pair</span>
        <span className="vec-note">low ten bits of each</span>
      </div>
      <div className={cx("wt-esc-pair", phase)}>
        <span>0x10000 +</span>
        {escape.quads.map((quad) => (
          <code key={quad.role} title={quad.role}>
            {phase === "future" ? "·" : (quad.value & 0x3ff).toString(2).padStart(10, "0")}
          </code>
        ))}
      </div>
    </div>
  );
}

/** The scalar's bits above the bytes that carry them. */
function Encoding({ escape, phase }: { escape: Escape; phase: Phase }) {
  const future = phase === "future";
  return (
    <div className="wt-esc-row">
      <div className="vec-gutter">
        <span className="vec-op">UTF-8</span>
        <span className="vec-note">marker and scalar bits</span>
      </div>
      <div className="wt-esc-bytes">
        {escape.decoded.map((byte, i) => {
          const { marker, payload } = splitByte(byte);
          return (
            <div key={i} className={cx("wt-esc-encoded", phase)}>
              <span className="bits-of">
                {future ? "·" : <><i>{marker}</i><b>{payload}</b></>}
              </span>
              <small>{future ? "·" : hex(byte)}</small>
            </div>
          );
        })}
        <span className={cx("wt-esc-text", phase)}>{future ? "·" : escape.decodedText}</span>
      </div>
    </div>
  );
}

function View({ scene, frame, context }: { scene: SceneOf<"escape">; frame: number; context: SceneContext }) {
  const e = scene.escape;
  const cut = cutAt(scene, context);
  if (e.form === "simple") {
    const phase = phaseOf(1, frame);
    return (
      <Stack label="Escape">
        <Source escape={e} cut={cut} frame={frame} />
        <div className="wt-esc-row">
          <div className="vec-gutter">
            <span className="vec-op">table</span>
            <span className="vec-note">cell 0x{hex(e.selector)}</span>
          </div>
          <div className="wt-esc-bytes">
            <span className={cx("wt-esc-cell", phase)}>{phase === "future" ? "·" : hex(e.tableEntry ?? e.decoded[0])}</span>
            <span className="wt-arrow">→</span>
            <span className={cx("wt-esc-text", phase)}>{phase === "future" ? "·" : glyph(e.decoded[0])}</span>
          </div>
        </div>
      </Stack>
    );
  }
  return (
    <Stack label="Escape">
      <Source escape={e} cut={cut} frame={frame} />
      <div className="wt-esc-row">
        <div className="vec-gutter">
          <span className="vec-op">value</span>
        </div>
        <div className="wt-values">
          {e.quads.map((quad, i) => (
            <Value key={i} label={quad.role} phase={phaseOf(2, frame)}>
              0x{hex4(quad.value)}
            </Value>
          ))}
          {e.form === "surrogatePair" && (
            <Value label="scalar" phase={phaseOf(3, frame)}>
              {e.scalar}
            </Value>
          )}
        </div>
      </div>
      {e.form === "surrogatePair" && <Pair escape={e} phase={phaseOf(3, frame)} />}
      <Encoding escape={e} phase={phaseOf(encodeFrame(e), frame)} />
    </Stack>
  );
}

export const escape: SceneModule<"escape"> = { title: () => "escape", frames, View };
