import { cx } from "../../lib/cx";
import { glyph, phaseOf } from "../lib/format";
import type { SceneFrame, SceneModule } from "../lib/scene";
import { mark } from "../lib/scene";
import { Stack, Value } from "../parts";
import type { SceneOf } from "../types";

// `true`, `false` and `null`. With the whole literal in the chunk it is one unaligned 32-bit load
// compared against a constant; cut by a chunk it is matched a byte at a time against an index the
// parser keeps.

function frames(scene: SceneOf<"literal">): SceneFrame[] {
  const l = scene.literal;
  if (l.whole) {
    return [
      { op: "ldur", note: "Four bytes are loaded as one 32-bit word.", marks: mark(scene, 0, 4, "window") },
      {
        op: "cmp",
        note: `The word is compared with the constant for ${l.text}. One compare stands in for four.`,
        marks: mark(scene, 0, l.bytes.length, "cursor")
      }
    ];
  }
  const finished = l.indexAfter === l.literalLength;
  return [
    {
      op: "cmp",
      note: finished
        ? `The remaining bytes match from index ${l.indexBefore}. The literal is complete and the sink receives it.`
        : `${l.indexAfter} of ${l.literalLength} bytes match before the chunk ends. The parser keeps the index.`,
      marks: mark(scene, 0, l.bytes.length, "cursor")
    }
  ];
}

function View({ scene, frame }: { scene: SceneOf<"literal">; frame: number }) {
  const l = scene.literal;
  if (l.whole) {
    return (
      <Stack label="Literal compare">
        <div className="wt-values">
          <Value label="loaded">{l.word}</Value>
          <Value label={`"${l.text}"`} phase={phaseOf(1, frame)}>
            {l.expected}
          </Value>
          <Value label="equal" phase={phaseOf(1, frame)}>
            {l.word === l.expected ? "yes" : "no"}
          </Value>
        </div>
      </Stack>
    );
  }
  return (
    <Stack label="Literal progress">
      <div className="wt-literal">
        {Array.from(l.text).map((character, i) => (
          <span
            key={i}
            className={cx(
              "wt-literal-cell",
              i < l.indexBefore && "before",
              i >= l.indexBefore && i < l.indexAfter && "now",
              i >= l.indexAfter && "after"
            )}
          >
            {glyph(character.charCodeAt(0))}
          </span>
        ))}
        <span className="wt-dim">
          literalIndex {l.indexBefore} → {l.indexAfter}
        </span>
      </div>
    </Stack>
  );
}

export const literal: SceneModule<"literal"> = { title: () => "literal", frames, View };
