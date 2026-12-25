import { byteCells, hex, phaseOf } from "../lib/format";
import type { SceneFrame, SceneModule } from "../lib/scene";
import { mark } from "../lib/scene";
import { Stack, TableStrip, VectorOp, VectorRow } from "../parts";
import type { SceneOf } from "../types";

// Finding the end of a run of whitespace. Each byte's low nibble indexes a sixteen-entry table
// holding the one whitespace byte with that nibble; the byte is whitespace exactly when the table
// gives it back.

function frames(scene: SceneOf<"whitespace">): SceneFrame[] {
  const w = scene.whitespace;
  const count = w.end - w.from;
  const found = `${count} whitespace ${count === 1 ? "byte" : "bytes"}. The parser resumes at the byte after.`;
  if (w.path === "scalar") {
    return [
      {
        op: "cmp",
        note: `Fewer than sixteen bytes are left in the chunk, so they are tested one at a time. ${found}`,
        marks: [...mark(scene, w.from, w.end, "cursor"), ...mark(scene, w.end, w.end + 1, "next")]
      }
    ];
  }
  const window = mark(scene, w.from, w.from + w.lanes.length, "window");
  return [
    { op: "ldr", note: "Sixteen bytes are loaded from the cursor.", marks: window },
    { op: "and", note: "Each byte's low nibble is kept as a table index.", marks: window },
    { op: "tbl", note: "Each lane looks up the whitespace byte that has its nibble.", marks: window },
    { op: "cmeq", note: "A lane is whitespace exactly when the table gave its own byte back.", marks: window },
    {
      op: "first miss",
      note: found,
      marks: [...mark(scene, w.from, w.end, "cursor"), ...mark(scene, w.end, w.end + 1, "next")]
    }
  ];
}

function View({ scene, frame }: { scene: SceneOf<"whitespace">; frame: number }) {
  const w = scene.whitespace;
  const bytes = w.lanes.map((lane) => lane.byte);
  const firstMiss = w.lanes.findIndex((lane) => !lane.isWhitespace);
  if (w.path === "scalar") {
    return (
      <Stack label="Whitespace run">
        <VectorRow
          op="bytes"
          cells={byteCells(bytes).map((cell, i) => ({ ...cell, on: w.lanes[i].isWhitespace && (firstMiss === -1 || i < firstMiss), marked: i === firstMiss }))}
          phase="now"
        />
      </Stack>
    );
  }
  const table = { name: "whitespace table", indexedBy: "byte & 0x0F", entries: w.table, bitLabels: [] };
  return (
    <Stack label="Whitespace run">
      <VectorRow op="ldr" note="input" cells={byteCells(bytes)} phase={phaseOf(0, frame)} />
      <VectorOp symbol="&" label="0x0F" phase={phaseOf(1, frame)} />
      <VectorRow
        op="and"
        note="index"
        cells={w.lanes.map((lane) => ({ text: lane.index.toString(16).toUpperCase() }))}
        phase={phaseOf(1, frame)}
      />
      <TableStrip table={table} touched={frame >= 2 ? new Set(w.lanes.map((lane) => lane.index)) : undefined} dim={frame < 2} />
      <VectorRow
        op="tbl"
        note="entry"
        cells={w.lanes.map((lane) => ({ text: hex(lane.entry), dim: lane.entry === 0 }))}
        phase={phaseOf(2, frame)}
      />
      <VectorOp symbol="==" label="input" phase={phaseOf(3, frame)} />
      <VectorRow
        op="cmeq"
        note="whitespace"
        kind="mask"
        cells={w.lanes.map((lane, i) => ({
          text: lane.isWhitespace ? "FF" : "00",
          on: lane.isWhitespace,
          marked: frame >= 4 && i === firstMiss
        }))}
        phase={phaseOf(3, frame)}
      />
    </Stack>
  );
}

export const whitespace: SceneModule<"whitespace"> = { title: () => "whitespace", frames, View };
