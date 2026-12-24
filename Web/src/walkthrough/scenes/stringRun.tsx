import type { Cell, Phase } from "../lib/format";
import { byteCells, diff, glyph, hex, maskCells, phaseOf, utf8Glyphs } from "../lib/format";
import type { SceneContext, SceneFrame, SceneModule } from "../lib/scene";
import { mark } from "../lib/scene";
import { Stack, Value, VectorOp, VectorRow } from "../parts";
import type { SceneOf, StringRun, StringRunBlock } from "../types";
import { FRAMES_PER_BLOCK, plural, runPlan, stopByte, stopNames } from "./strings";
import "./strings.css";

// Finding where a run of plain string content ends. Three compares find a quote, a backslash or a
// control byte; everything before the first of them is content. The bytes passed over are ORed
// together on the way, which leaves a top bit set if any of them was not ASCII.

function ending(run: StringRun): string {
  const count = plural(run.end - run.from, "byte");
  return run.stoppedOn === "chunkEnd"
    ? `The chunk ends before the string does: ${count} of content.`
    : `The ${stopNames[run.stoppedOn]} ends the run: ${count} of content.`;
}

function frames(scene: SceneOf<"stringRun">): SceneFrame[] {
  const run = scene.stringRun;
  const resolved = [...mark(scene, run.from, run.end, "cursor"), ...mark(scene, run.end, run.end + 1, "next")];
  if (run.peeled) {
    return [
      {
        op: "cmp",
        note: `The first byte is a ${stopNames[run.stoppedOn]}, so the run is empty. No vector is loaded.`,
        marks: resolved
      }
    ];
  }
  const out: SceneFrame[] = [];
  run.blocks.forEach((block, i) => {
    const window = mark(scene, block.offset, block.offset + block.bytes.length, "window");
    const last = i === run.blocks.length - 1 && run.tail.length === 0;
    out.push(
      { op: "ldr", note: i === 0 ? "Sixteen bytes are loaded from the cursor." : "The next sixteen bytes are loaded.", marks: window },
      { op: "cmeq", note: "Each lane is compared with the quote.", marks: window },
      { op: "cmeq", note: "Each lane is compared with the backslash.", marks: window },
      {
        op: "cmhi",
        note: "Each lane is tested for a control byte, below 0x20. On arm64 one compare covers this and the quote: (byte ^ 2) <= 0x20.",
        marks: window
      },
      { op: "orr", note: "The masks are combined: a set lane is a byte that ends the run.", marks: window },
      block.anyHit
        ? { op: "first hit", note: `Lane ${block.hitLane} is the first one set. ${ending(run)}`, marks: resolved }
        : {
            op: "orr",
            note: `No lane is set, so all sixteen bytes are content. They are ORed into scanned, where a top bit marks a non-ASCII byte.${last ? ` ${ending(run)}` : ""}`,
            marks: last ? resolved : window
          }
    );
  });
  if (run.tail.length > 0) {
    const left = run.to - run.tail[0].offset;
    out.push({
      op: "cmp",
      note: `${plural(left, "byte")} of the chunk ${left === 1 ? "is" : "are"} left, under sixteen, so they are tested one at a time. ${ending(run)}`,
      marks: resolved
    });
  }
  return out.length > 0 ? out : [{ op: "cmp", note: "The chunk has no bytes left to scan.", marks: resolved }];
}

/** A byte row whose multi-byte characters are drawn on their lead byte. */
function contentCells(bytes: number[]): Cell[] {
  const glyphs = utf8Glyphs(bytes);
  return byteCells(bytes).map((cell, i) => ({ ...cell, text: glyphs[i] }));
}

function Block({ block, start, frame }: { block: StringRunBlock; start: number; frame: number }) {
  const at = (row: number) => phaseOf(start + row, frame);
  const resolved = frame >= start + FRAMES_PER_BLOCK - 1;
  const end = block.anyHit ? block.hitLane : block.bytes.length;
  return (
    <div className="wt-run-block">
      <VectorRow
        op="ldr"
        note="input"
        cells={contentCells(block.bytes).map((cell, i) =>
          resolved ? { ...cell, on: i < end, marked: block.anyHit && i === end, dim: i > end } : cell
        )}
        phase={at(0)}
      />
      <VectorRow op="cmeq" note={'== "'} kind="mask" cells={maskCells(block.isQuote, "var(--series-2)")} phase={at(1)} />
      <VectorRow op="cmeq" note={"== \\"} kind="mask" cells={maskCells(block.isBackslash, "var(--series-2)")} phase={at(2)} />
      <VectorRow op="cmhi" note="< 0x20" kind="mask" cells={maskCells(block.isControl, "var(--series-2)")} phase={at(3)} />
      <VectorOp symbol="|" label="any of the three" phase={at(4)} />
      <VectorRow
        op="orr"
        note="ends the run"
        kind="mask"
        cells={maskCells(block.hit, "var(--series-2)").map((cell, i) => ({
          ...cell,
          marked: resolved && block.anyHit && i === block.hitLane
        }))}
        phase={at(4)}
      />
    </div>
  );
}

/** One register for the whole run, updated in place at the end of each block. */
function Scanned({ run, frame }: { run: StringRun; frame: number }) {
  const done = Math.min(Math.floor((frame + 1) / FRAMES_PER_BLOCK), run.blocks.length);
  const block = run.blocks[Math.max(done - 1, 0)];
  const updating = done > 0 && frame === done * FRAMES_PER_BLOCK - 1;
  const phase: Phase = done === 0 ? "future" : updating && done === 1 ? "now" : "past";
  const changed = diff(block.scannedAfter, run.blocks[done - 2]?.scannedAfter);
  return (
    <VectorRow
      op="scanned"
      note={block.anyHit ? "| bytes before the hit" : "|= input"}
      cells={block.scannedAfter.map((byte, i) => ({
        text: hex(byte),
        on: byte >= 0x80,
        tone: "var(--series-7)",
        dim: byte === 0,
        changed: updating && changed[i]
      }))}
      phase={phase}
      epoch={done}
    />
  );
}

function View({ scene, frame, context }: { scene: SceneOf<"stringRun">; frame: number; context: SceneContext }) {
  const run = scene.stringRun;
  const plan = runPlan(run);
  const stop = stopByte(scene, context);
  const result = phaseOf(plan.last, frame);
  return (
    <Stack label="String run">
      <div className="wt-strings">
        {run.peeled && (
          <VectorRow
            op="cmp"
            note="first byte"
            cells={[
              stop === undefined
                ? { text: "", sub: "", marked: true, title: stopNames[run.stoppedOn] }
                : { text: glyph(stop), sub: hex(stop), marked: true, title: stopNames[run.stoppedOn] }
            ]}
            phase="now"
          />
        )}
        {run.blocks.map((block, i) => (
          <Block key={block.offset} block={block} start={plan.blocks[i]} frame={frame} />
        ))}
        {run.blocks.length > 0 && <Scanned run={run} frame={frame} />}
        {run.tail.length > 0 && (
          <VectorRow
            op="cmp"
            note="byte by byte"
            cells={contentCells(run.tail.map((t) => t.byte)).map((cell, i) => ({
              ...cell,
              on: !run.tail[i].terminates,
              marked: run.tail[i].terminates
            }))}
            phase={phaseOf(plan.tail, frame)}
          />
        )}
        <div className="wt-run-result">
          <Value label="content" phase={result}>{plural(run.end - run.from, "byte")}</Value>
          <Value label="stopped on" phase={result}>{stopNames[run.stoppedOn]}</Value>
          <Value label="containsNonASCII" phase={result}>{String(run.containsNonASCII)}</Value>
        </div>
      </div>
    </Stack>
  );
}

export const stringRun: SceneModule<"stringRun"> = { title: () => "streamStringRun", frames, View };
