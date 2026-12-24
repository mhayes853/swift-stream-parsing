import { byteCells, maskCells } from "../lib/format";
import type { Cell } from "../lib/format";
import type { SceneFrame, SceneModule, SceneViewProps } from "../lib/scene";
import { mark } from "../lib/scene";
import { Stack, VectorOp, VectorRow } from "../parts";
import type { SceneOf, SWARStep } from "../types";
import type { Timeline } from "./numbers";
import { keptByte, lanesOf, plural, timeline } from "./numbers";
import "./numbers.css";

// An integer of one to eight digits converted in one 64-bit register. The load ends at the token,
// so the digits sit in the top bytes and whatever came before them is masked to leading zeros.

const FRAME_OF: Record<string, ShortFrame> = {
  load: "load", mask: "mask", masked: "mask", bias: "bias", validate: "validate",
  pairs: "pairs", quads: "quads", value: "value"
};
type ShortFrame = "load" | "mask" | "bias" | "validate" | "pairs" | "quads" | "value";

function framesFor(scene: SceneOf<"shortInteger">): Timeline<ShortFrame> {
  // The kernel returns at the digit test when a byte is not a digit.
  return timeline<ShortFrame>(
    scene.shortInteger.value === "nil"
      ? ["load", "mask", "bias", "validate"]
      : ["load", "mask", "bias", "validate", "pairs", "quads", "value"]
  );
}

function frames(scene: SceneOf<"shortInteger">): SceneFrame[] {
  const s = scene.shortInteger;
  const end = s.loadFrom + 8;
  const digits = mark(scene, end - s.digitCount, end, "cursor");
  const before = 8 - s.digitCount;
  const all: Record<ShortFrame, SceneFrame> = {
    load: {
      op: "ldur",
      note: "The eight bytes that end at the token are loaded as one word.",
      marks: [...mark(scene, s.loadFrom, end, "window"), ...digits]
    },
    mask: {
      op: "and",
      note:
        before === 0
          ? "The token fills the word, so the mask keeps every byte."
          : `The ${plural(before, "byte")} before the token ${before === 1 ? "is" : "are"} cleared, which makes ${before === 1 ? "it a leading zero" : "them leading zeros"}.`,
      marks: digits
    },
    bias: { op: "sub", note: "Subtracting the character 0 from each kept byte leaves its digit.", marks: digits },
    validate: {
      op: "tst",
      note:
        s.value === "nil"
          ? "A byte is not a digit, so the kernel returns nothing."
          : "Bit 7 of a byte would be set if it were not a digit. None is.",
      marks: digits
    },
    pairs: { op: "mul", note: "One multiply and a shift join neighbouring digits into two-digit numbers.", marks: digits },
    quads: { op: "mul", note: "A second joins neighbouring pairs into four-digit numbers.", marks: digits },
    value: { op: "mul", note: `A third joins the two halves: ${s.value}.`, marks: digits }
  };
  return framesFor(scene).names.map((name) => all[name]);
}

function cellsFor(step: SWARStep, digitCount: number): Cell[] {
  const live = (lane: number) => lane >= 8 - digitCount;
  switch (step.label) {
    case "load":
    case "masked":
      return byteCells(step.bytes, { live }).map((cell, lane) =>
        step.label === "masked" && !live(lane) ? { ...cell, text: "0" } : cell
      );
    case "mask":
      return maskCells(step.bytes.map((byte) => byte !== 0));
    case "validate":
      return step.bytes.map((byte) => ({ text: byte === 0 ? "0" : "80", marked: byte !== 0 }));
    case "bias":
      return step.bytes.map((byte, lane) => ({ text: String(byte), on: live(lane), dim: !live(lane) }));
    default: {
      // The low half of each lane is the result; the next stage's mask clears the rest.
      const width = laneWidth(step);
      return step.bytes.map((byte, i) => ({
        text: byte.toString(16).toUpperCase().padStart(2, "0"),
        on: keptByte(i, width) && lanesOf(step, width)[Math.floor(i / width)] !== 0n && inValue(step, i, width),
        dim: !keptByte(i, width)
      }));
    }
  }
}

function laneWidth(step: SWARStep): number {
  return step.label === "pairs" ? 2 : step.label === "quads" ? 4 : 8;
}

function kept(step: SWARStep, width: number): bigint[] {
  const mask = (1n << BigInt(width * 4)) - 1n;
  return lanesOf(step, width).map((lane) => lane & mask);
}

/** Whether byte `i` is one the lane's number reaches. */
function inValue(step: SWARStep, i: number, width: number): boolean {
  return kept(step, width)[Math.floor(i / width)] >> BigInt((i % width) * 8) !== 0n;
}

/** The numbers a reduced word holds, first lane first. */
function reading(step: SWARStep): string {
  if (!["pairs", "quads", "value"].includes(step.label)) return "";
  return kept(step, laneWidth(step)).join(" · ");
}

const OPS: Record<string, { symbol: string; label: string }> = {
  masked: { symbol: "&", label: "mask" },
  bias: { symbol: "−", label: "'0' in each kept byte" },
  validate: { symbol: "?", label: "over 9" },
  pairs: { symbol: "×", label: "10 and 1, then >> 8" },
  quads: { symbol: "×", label: "100 and 1, then >> 16" },
  value: { symbol: "×", label: "10000 and 1, then >> 32" }
};

function View({ scene, frame }: SceneViewProps<"shortInteger">) {
  const s = scene.shortInteger;
  const time = framesFor(scene);
  return (
    <Stack label="Short integer">
      {s.steps.map((step) => {
        const phase = time.phase(FRAME_OF[step.label], frame);
        const op = OPS[step.label];
        return (
          <div key={step.label}>
            {op && <VectorOp symbol={op.symbol} label={op.label} phase={phase} />}
            <div className="wt-swar">
              <VectorRow
                op={step.op}
                note={step.label}
                kind={step.label === "mask" ? "mask" : "bytes"}
                cells={cellsFor(step, s.digitCount)}
                phase={phase}
              />
              <span className="wt-swar-word">
                {phase !== "future" && (
                  <>
                    {reading(step) && <strong>{reading(step)}</strong>}
                    <code>0x{step.hex}</code>
                  </>
                )}
              </span>
            </div>
          </div>
        );
      })}
    </Stack>
  );
}

export const shortInteger: SceneModule<"shortInteger"> = { title: () => "streamShortInteger", frames, View };
