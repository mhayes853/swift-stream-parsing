import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, it } from "vitest";
import data from "../../content/benchmarks.json";
import { chart, formatTime, summaries, type Metric } from "./throughput";

describe("benchmarks.json", () => {
  const { source } = data;
  const log = readFileSync(resolve(import.meta.dirname, "../../..", source.file), "utf8");
  const section = log.split(`## ${source.heading}\n`)[1].split("\n## ")[0];

  it("identifies the run and leads with Twitter", () => {
    expect(section).toContain(`*Recorded ${data.recorded}.*`);
    expect(section).toContain(data.machine);
    expect(section).toContain(`Swift ${data.swift}`);
    expect(data.payloads[0].name).toBe("Twitter");
    expect(data.decoders[0]).toBe("StreamParsing");
    expect(data.consumers).toEqual(["View", "Snapshot", "PartialJSONDecoder"]);
  });

  it.each(Object.keys(source.tables) as Metric[])("matches every row and column of %s", (metric) => {
    const heading = source.tables[metric];
    const table = section.split("\n\n").find((block) => block.startsWith(`| ${heading} |`))!;
    const cells = (line: string) => line.split("|").slice(1, -1).map((c) => c.trim());
    const [header, , ...rows] = table.split("\n");
    expect(cells(header)).toEqual([heading, ...chart(metric).series]);
    const recorded = new Map(rows.map((line) => {
      const [name, ...values] = cells(line);
      return [name, values.map((v) => Number(v.replaceAll(",", "")))];
    }));
    const published = metric === "decode"
      ? data.payloads.map((row) => [row.name, row.decode] as const)
      : data.streams.map((row) => [`${row.name}, ${row.schedule}`, row[metric]] as const);
    expect(published).toHaveLength(rows.length);
    expect(new Map(published)).toEqual(recorded);
  });
});

describe("chart", () => {
  it.each(["decode", "time", "allocations"] as const)("keeps every %s point inside the axis", (metric) => {
    const { rows, ticks } = chart(metric);
    expect(ticks[0].position).toBe(0);
    expect(ticks.at(-1)!.position).toBe(100);
    for (const point of rows.flatMap((r) => r.points)) {
      expect(point.position).toBeGreaterThan(0);
      expect(point.position).toBeLessThanOrEqual(100);
    }
  });

  it("uses proportional lengths for decoding and equal spacing for each decade of streaming", () => {
    expect(chart("decode").rows[0].points[0].position).toBeCloseTo(100 * 2287 / 2500);
    expect(chart("allocations").rows[0].points[0].position).toBeCloseTo(25 * Math.log10(3200 / 100));
    expect(chart("time").ticks[3]).toEqual({ label: "10 ms", position: 50 });
  });

  it("labels time units and reports the highest StreamParsing median", () => {
    expect([93.4, 19500, 1210000].map(formatTime)).toEqual(["93.4 µs", "19.5 ms", "1.21 s"]);
    expect(summaries.time).toContain("927.2 µs");
    expect(summaries.decode).toContain("12 of 12");
    for (const { allocations: [view, snapshot, repair] } of data.streams) {
      expect(Math.max(view, snapshot)).toBeLessThan(repair);
    }
  });
});
