import { byteCells } from "../lib/format";
import type { SceneFrame, SceneModule } from "../lib/scene";
import { mark } from "../lib/scene";
import { ContainerBits, Stack, StatePill, VectorRow } from "../parts";
import type { Carry, SceneOf } from "../types";

// A chunk boundary. Everything the parser knows between two `parse` calls is a handful of fields;
// this draws the ones that are holding something.

const LITERALS = ["true", "false", "null"];

/** What the parser is holding across the boundary, as one sentence. */
export function carried(carry: Carry): string {
  const f = carry.fields;
  if (carry.first) return "A new parser holds no input: one state, a depth and a register of container bits.";
  if (f.pendingUTF8.length > 0) {
    return `The chunk ended ${f.pendingUTF8.length} bytes into a character. They are held, and the string resumes when the rest arrives.`;
  }
  if (f.state === "unicode") {
    return `The chunk ended inside a \\u escape: ${4 - f.unicodeRemaining} of 4 hex digits are folded into a number, ${f.unicodeRemaining} to come.`;
  }
  if (f.state === "literal") {
    return `The chunk ended inside ${LITERALS[f.literalKind] ?? "a literal"}: the parser keeps how many of its bytes matched, not the bytes.`;
  }
  if (f.buffer.length > 0) {
    return f.isKeyToken
      ? "The chunk ended inside a key. Keys are matched whole, so its bytes were copied to the parser's buffer."
      : "The chunk ended inside a number. Numbers are converted whole, so its digits were copied to the parser's buffer.";
  }
  if (f.state === "inString") return "The chunk ended inside a string. Its content so far is already in the sink; nothing is held.";
  return "The chunk ended between tokens. Nothing is held.";
}

function frames(scene: SceneOf<"carry">): SceneFrame[] {
  const c = scene.carry;
  return [
    {
      op: c.first ? "JSONParser()" : `state = ${c.fields.state}`,
      note: carried(c),
      marks: mark(scene, 0, c.arriving, "window")
    }
  ];
}

function View({ scene }: { scene: SceneOf<"carry"> }) {
  const c = scene.carry;
  const f = c.fields;
  return (
    <Stack label="Parser state between chunks">
      <div className="wt-carry">
        <div className="wt-carry-fields">
          <div>
            <span className="wt-dim">state</span>
            <StatePill state={f.state} phase="now" />
          </div>
          <div>
            <span className="wt-dim">depth {f.depth}</span>
            <ContainerBits containers={f.containers} />
          </div>
          {f.state === "unicode" && (
            <div>
              <span className="wt-dim">unicodeValue</span>
              <code>
                0x{f.unicodeValue.toString(16).toUpperCase().padStart(4 - f.unicodeRemaining, "0")}
                <span className="wt-dim">{"_".repeat(f.unicodeRemaining)}</span>
              </code>
            </div>
          )}
          {f.state === "literal" && (
            <div>
              <span className="wt-dim">literalIndex</span>
              <code>
                {(LITERALS[f.literalKind] ?? "").slice(0, f.literalIndex)}
                <span className="wt-dim">{(LITERALS[f.literalKind] ?? "").slice(f.literalIndex)}</span>
              </code>
            </div>
          )}
        </div>
        {f.buffer.length > 0 && (
          <VectorRow op="buffer" note={f.isKeyToken ? "key bytes" : "number bytes"} cells={byteCells(f.buffer)} phase="now" />
        )}
        {f.pendingUTF8.length > 0 && (
          <VectorRow op="pendingUTF8" note="held" cells={byteCells(f.pendingUTF8)} phase="now" />
        )}
        <p className="wt-carry-arriving">
          {c.arriving} bytes arrive
        </p>
      </div>
    </Stack>
  );
}

export const carry: SceneModule<"carry"> = { title: () => "between chunks", frames, View };
