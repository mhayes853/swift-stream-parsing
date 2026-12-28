import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, it } from "vitest";
import data from "../../content/benchmarks.json";
import { chart, columns, formatTime, NOT_RUN, summaries, type Metric } from "./throughput";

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
    expect(data.parsers).toEqual(["Raw"]);
    expect(data.consumers).toEqual(["View", "Snapshot", "PartialJSONDecoder"]);
  });

  it.each(Object.keys(source.tables) as Metric[])("matches the cited columns of %s", (metric) => {
    const heading = source.tables[metric];
    const table = section.split("\n\n").find((block) => block.startsWith(`| ${heading} |`))!;
    const cells = (line: string) => line.split("|").slice(1, -1).map((c) => c.trim());
    const [header, , ...rows] = table.split("\n");
    // The raw table has a second column, for partial values, which the site does not show.
    const shown = columns[metric];
    expect(cells(header).slice(0, shown.length + 1)).toEqual([heading, ...shown]);
    expect(chart(metric).series).toHaveLength(shown.length);
    const recorded = new Map(rows.map((line) => {
      const [name, ...values] = cells(line);
      return [name, values.slice(0, shown.length).map((v) => (v === "—" ? null : Number(v.replaceAll(",", ""))))] as const;
    }).filter(([, values]) => values[0] !== null));
    const published = metric === "decode" || metric === "raw"
      ? data.payloads.flatMap((row) => (row[metric] ? [[row.name, row[metric]] as const] : []))
      : data.streams.map((row) => [`${row.name}, ${row.chunk} chunks`, row[metric]] as const);
    expect(published).toHaveLength(recorded.size);
    expect(new Map(published)).toEqual(recorded);
  });

  it("streams every document it decodes and gives the recorded number of chunks", () => {
    // "Twitter full" is the same bytes as "Twitter".
    expect(data.streams.map(({ name }) => name))
      .toEqual(data.payloads.map(({ name }) => name).filter((name) => name !== "Twitter full"));
    for (const { name, chunk, updates } of data.streams) {
      expect(section).toMatch(new RegExp(`\\| ${name}, ${chunk} chunks \\|.*\\| ${updates} \\|`));
    }
  });
});

describe("chart", () => {
  it.each(["decode", "raw", "time", "allocations"] as const)("keeps every %s point inside the axis", (metric) => {
    const { rows, ticks } = chart(metric);
    expect(ticks[0].position).toBe(0);
    expect(ticks.at(-1)!.position).toBe(100);
    for (const point of rows.flatMap((r) => r.points)) {
      if (point.position === null) {
        expect(point.label).toBe(NOT_RUN);
        expect(point.omitted).toBeTruthy();
        continue;
      }
      expect(point.position).toBeGreaterThan(0);
      expect(point.position).toBeLessThanOrEqual(100);
    }
  });

  it("uses proportional lengths for decoding and equal spacing for each decade of streaming", () => {
    expect(chart("decode").rows[0].points[0].position).toBeCloseTo(100 * 2307 / 2500);
    expect(chart("allocations").rows[0].points[0].position).toBeCloseTo(20 * Math.log10(1.67 / 0.1));
    expect(chart("time").ticks[3]).toEqual({ label: "100 µs", position: 50 });
  });

  it("leaves out payloads with no raw figure and names the slowest and fastest", () => {
    expect(chart("raw").rows).toHaveLength(9);
    expect(chart("raw").rows[0].note).not.toBe(chart("decode").rows[0].note);
    expect(chart("raw").rows.map((row) => row.name)).not.toContain("Twitter full");
    expect(summaries.raw).toContain("989 MB/s on Mesh to 5,323 MB/s on LLM message");
  });

  it("names both ways of reading a stream as this library's and explains every reader", () => {
    for (const metric of ["decode", "time", "allocations"] as const) {
      for (const { description } of chart(metric).series) expect(description).not.toBe("");
    }
    expect(chart("time").series.map(({ name }) => name))
      .toEqual(["StreamParsing, in place", "StreamParsing, copy", "PartialJSONDecoder"]);
  });

  it("labels time units and reports the highest StreamParsing median", () => {
    expect([212, 3993, 849919, 29900000].map(formatTime)).toEqual(["212 ns", "3.99 µs", "850 µs", "29.9 ms"]);
    expect(summaries.time).toBe("StreamParsing took at most 3.99 µs per chunk. PartialJSONDecoder took between 22.7 µs and 29.9 ms.");
    expect(summaries.allocations).toContain("on all 6 documents");
    expect(summaries.decode).toContain("12 of 12");
  });
});
