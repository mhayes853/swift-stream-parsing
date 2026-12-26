import { cx } from "../../lib/cx";
import { byteCells, phaseOf } from "../lib/format";
import type { SceneContext, SceneFrame, SceneModule, TapeMark } from "../lib/scene";
import { Stack, VectorRow } from "../parts";
import type { FieldTable, KeyMatchStep, SceneOf } from "../types";

// Finding the member a key names. The key's first eight bytes are one 64-bit word; each entry of
// the type's field table holds its own key the same way, so a candidate is ruled out by one
// integer compare and a length compare.

function tableOf(scene: SceneOf<"keyMatch">, context: SceneContext): FieldTable {
  return context.trace.model.tables[scene.keyMatch.table];
}

function verdict(step: KeyMatchStep, key: string): string {
  if (step.hit) return `${key}: the word and the length both match.`;
  if (!step.wordEqual) return `${key}: the words differ.`;
  if (!step.lengthEqual) return `${key}: the words match but the lengths differ.`;
  return `${key}: the first eight bytes match but the rest does not.`;
}

function frames(scene: SceneOf<"keyMatch">, context: SceneContext): SceneFrame[] {
  const k = scene.keyMatch;
  const table = tableOf(scene, context);
  // An in-place key sits between its quotes in the caller's buffer.
  const marks: TapeMark[] = k.inPlace
    ? [{ from: context.step.offset + 1, to: context.step.offset + 1 + k.length, kind: "window" }]
    : [];
  const out: SceneFrame[] = [
    {
      op: "ldr",
      note: k.inPlace
        ? "The key is read where it lies in the chunk. Its first eight bytes are one word, padded with zeros."
        : "The key was cut by a chunk, so it is read from the parser's buffer. Its first eight bytes are one word.",
      marks
    }
  ];
  for (const step of k.steps) {
    const entry = table.entries[step.entry];
    out.push({
      op: step.hit ? `field ${step.entry}` : "cmp",
      note:
        verdict(step, entry.key) +
        (step.hit ? ` The value is written at offset ${entry.offset} of ${table.name}.` : ""),
      marks
    });
  }
  if (k.matched < 0) {
    out.push({ op: "no field", note: "No entry matches. The sink will answer skip for this key's value.", marks });
  }
  return out;
}

function View({ scene, frame, context }: { scene: SceneOf<"keyMatch">; frame: number; context: SceneContext }) {
  const k = scene.keyMatch;
  const table = tableOf(scene, context);
  const visited = new Map(k.steps.map((step, i) => [step.entry, { step, at: i + 1 }]));
  return (
    <Stack label="Field table match">
      <VectorRow op="key" note={`${k.length} bytes`} cells={byteCells(k.wordBytes, { live: (lane) => lane < k.length })} phase={phaseOf(0, frame)} />
      <div className="wt-table-label">
        <span>
          {table.name}'s field table
        </span>
      </div>
      <div className="wt-entries">
        {table.entries.map((entry) => {
          const visit = visited.get(entry.index);
          const phase = visit ? phaseOf(visit.at, frame) : "future";
          const reached = visit !== undefined && phase !== "future";
          return (
            <div
              key={entry.index}
              className={cx("wt-entry", reached && (visit.step.hit ? "hit" : "miss"), phase === "now" && "now", !visit && "unvisited")}
            >
              <VectorRow
                op={entry.key}
                note={`${entry.keyLength} bytes · ${entry.kind}`}
                cells={byteCells(entry.wordBytes, { live: (lane) => lane < entry.keyLength }).map((cell, lane) => ({
                  ...cell,
                  on: reached && visit.step.hit,
                  marked: reached && !visit.step.hit && entry.wordBytes[lane] !== k.wordBytes[lane]
                }))}
              />
              <span className="wt-entry-verdict">{reached ? (visit.step.hit ? "match" : "≠") : ""}</span>
            </div>
          );
        })}
      </div>
    </Stack>
  );
}

export const keyMatch: SceneModule<"keyMatch"> = { title: () => "field table", frames, View };
