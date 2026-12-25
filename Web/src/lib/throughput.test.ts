import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, it } from "vitest";
import benchmarks from "../../content/benchmarks.json";
import { type Benchmarks, caption, chartGroups, formatValue, niceScale, percentOf } from "./throughput";

const data = benchmarks as Benchmarks;

describe("niceScale", () => {
  it("starts at zero and ends at or above the largest value", () => {
    expect(niceScale(5430)).toEqual({ max: 6000, ticks: [0, 2000, 4000, 6000] });
    expect(niceScale(4000)).toEqual({ max: 4000, ticks: [0, 1000, 2000, 3000, 4000] });
    expect(niceScale(7)).toEqual({ max: 8, ticks: [0, 2, 4, 6, 8] });
    expect(niceScale(32)).toEqual({ max: 40, ticks: [0, 10, 20, 30, 40] });
  });

  it("falls back to a unit axis when there is nothing to plot", () => {
    expect(niceScale(0)).toEqual({ max: 1, ticks: [0, 1] });
  });
});

describe("chartGroups", () => {
  it("keeps file order and leaves out a bar with no value", () => {
    const { groups, scale } = chartGroups({
      ...data,
      payloads: [
        { name: "B", note: "", row: "B", values: { typed: 50 } },
        { name: "A", note: "", row: "A", values: { typed: 25, raw: 120 } }
      ]
    });
    expect(scale.max).toBe(150);
    expect(groups.map((g) => g.payload.name)).toEqual(["B", "A"]);
    expect(groups.map((g) => g.bars.map((b) => [b.series.id, b.value]))).toEqual([
      [["typed", 50]],
      [["raw", 120], ["typed", 25]]
    ]);
    expect(groups[1].bars[0].percent).toBe(80);
  });

  it("scales linearly", () => {
    expect(percentOf(1500, { max: 6000, ticks: [] })).toBe(25);
  });
});

it("formats values and the caption", () => {
  expect(formatValue(5430)).toBe("5,430");
  expect(formatValue(596)).toBe("596");
  expect(caption(data)).toContain("Apple M1 Pro, recorded 2026-12-12.");
});

describe("benchmarks.json", () => {
  it("leads with Twitter", () => {
    expect(data.payloads[0].name).toBe("Twitter");
  });

  it("matches the table it cites", () => {
    const { source } = benchmarks;
    const log = readFileSync(resolve(import.meta.dirname, "../../..", source.file), "utf8");
    const start = log.indexOf(`## ${source.heading}\n`);
    expect(start).toBeGreaterThan(-1);
    const end = log.indexOf("\n## ", start + 1);
    const section = log.slice(start, end === -1 ? undefined : end);
    expect(section).toContain(`*Recorded ${data.recorded}.*`);
    expect(section).toContain(data.machine);

    const table = section.slice(section.indexOf(`| ${source.table} |`)).split("\n\n")[0].trim().split("\n");
    const cells = (line: string) => line.split("|").slice(1, -1).map((c) => c.trim().replaceAll("**", ""));
    const column = cells(table[0]).indexOf(source.column);
    expect(column).toBeGreaterThan(0);

    // `Real Mesh - bulk / bulk discarding` holds two rows in one line.
    const recorded = new Map<string, number>();
    for (const line of table.slice(2)) {
      const row = cells(line);
      const [name, modes] = row[0].split(" - ");
      const values = row[column].split(" / ");
      modes.split(" / ").forEach((mode, i) => recorded.set(`${name} - ${mode}`, Number(values[i])));
    }
    for (const { row, values } of data.payloads) {
      expect(values.raw, `${row} raw`).toBe(recorded.get(`${row} - bulk`));
      expect(values.typed, `${row} typed`).toBe(recorded.get(`${row} - bulk discarding`));
    }
    const bulk = [...recorded.keys()].filter((k) => /- bulk( discarding)?$/.test(k));
    expect(data.payloads.flatMap((p) => Object.values(p.values))).toHaveLength(bulk.length);
  });
});
