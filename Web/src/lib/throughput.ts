import data from "../../content/benchmarks.json";

export const metrics = {
  decode: "Decoding",
  raw: "Raw parsing",
  time: "Stream time",
  allocations: "Allocations"
};
export type Metric = keyof typeof metrics;

interface Series {
  name: string;
  /** What this one does in the measurement, beside its colour above the chart. */
  description: string;
  /** The call an application makes to do the same. */
  api?: string;
}

// Keyed by the log's column. "View" and "Snapshot" are the library's words for two ways of reading
// a stream; the site says what each one does, and that both are StreamParsing.
const series: Record<string, Series> = {
  StreamParsing: { name: "StreamParsing", description: "This library. It fills its own storage, then converts that to the model." },
  JSONDecoder: { name: "JSONDecoder", description: "Foundation’s decoder, which ships with Swift." },
  "swift-yyjson": { name: "swift-yyjson", description: "A Swift decoder built on yyjson, a C library." },
  Raw: { name: "Raw parsing", description: "" },
  View: {
    name: "StreamParsing, in place",
    api: "withView",
    description: "Reads the field straight from the parser’s storage, and keeps nothing afterwards."
  },
  Snapshot: {
    name: "StreamParsing, copy",
    api: "current",
    description: "Takes a copy of everything parsed so far and keeps it until the next read, as an app holding UI state would."
  },
  PartialJSONDecoder: {
    name: "PartialJSONDecoder",
    description: "Closes off the unfinished JSON, then decodes all of it again from the first byte."
  }
};

export const columns: Record<Metric, string[]> = {
  decode: data.decoders,
  raw: data.parsers,
  time: data.consumers,
  allocations: data.consumers
};

export function formatValue(value: number): string {
  return value.toLocaleString("en-US");
}

// The log records microseconds. Keep the original precision for sub-millisecond values.
export function formatTime(us: number): string {
  if (us >= 1000000) return `${formatValue(us / 1000000)} s`;
  return us < 1000 ? `${formatValue(us)} µs` : `${formatValue(us / 1000)} ms`;
}

function compactCount(value: number) {
  return value.toLocaleString("en-US", { notation: "compact" });
}

export function chart(metric: Metric) {
  // Throughput of a whole document, against the streaming measures.
  const bulk = metric === "decode" || metric === "raw";
  const rows: { name: string; note: string; values: number[] }[] = bulk
    ? data.payloads.flatMap(({ name, note, rawNote, ...values }) => {
        const measured = (values as { decode: number[]; raw?: number[] })[metric];
        // A note about the model says nothing of the raw parser, which has none.
        return measured ? [{ name, note: (metric === "raw" && rawNote) || note, values: measured }] : [];
      })
    : data.streams.map(({ name, schedule, ...values }) => ({ name, note: `Read ${schedule}`, values: values[metric] }));
  const readers = columns[metric].map((column) => series[column]);
  // Streaming spans four orders of magnitude. Use points on a log axis so close
  // observations are distinguishable without suggesting a length from zero.
  const ticks = {
    decode: [0, 500, 1000, 1500, 2000, 2500],
    raw: [0, 1000, 2000, 3000, 4000, 5000, 6000],
    time: [10, 100, 1000, 10000, 100000, 1000000, 10000000],
    allocations: [100, 1000, 10000, 100000, 1000000]
  }[metric];
  const scale = bulk ? (v: number) => v : Math.log10;
  const start = scale(ticks[0]);
  const range = scale(ticks[ticks.length - 1]) - start;
  const position = (v: number) => (100 * (scale(v) - start)) / range;
  const format = metric === "time" ? formatTime : formatValue;
  return {
    bulk,
    series: readers,
    ticks: ticks.map((value) => ({
      position: position(value),
      label: metric === "allocations" ? compactCount(value) : format(value)
    })),
    rows: rows.map(({ name, note, values }) => ({
      name: name.replace("workspace edit tool call", "workspace edits"),
      note,
      points: values.map((value, index) => ({ name: readers[index].name, label: format(value), position: position(value) }))
    }))
  };
}

export const headlines = data.payloads.filter(({ name }) => name === "Twitter" || name === "LLM message")
  .map(({ name, decode }) => ({ name, value: decode[data.decoders.indexOf("StreamParsing")] }));

const wins = data.payloads.filter(({ decode }) => decode[0] > Math.max(...decode.slice(1))).length;
const parsed = data.payloads.flatMap(({ name, raw }) => (raw?.[0] ? [{ name, value: raw[0] }] : []))
  .sort((a, b) => a.value - b.value);
const least = parsed[0];
const most = parsed[parsed.length - 1];
const slowest = Math.max(...data.streams.flatMap(({ time }) => time.slice(0, 2)));
const quickestRepair = Math.min(...data.streams.map(({ time }) => time[2]));
export const summaries = {
  decode: `StreamParsing had the highest throughput on ${wins} of ${data.payloads.length} payloads. All three decoders produced the same Swift values.`,
  raw: `The parser alone ran from ${formatValue(least.value)} MB/s on ${least.name} to ${formatValue(most.value)} MB/s on ${most.name}.`,
  time: `StreamParsing took at most ${formatTime(slowest)} per document. PartialJSONDecoder took at least ${formatTime(quickestRepair)}.`,
  allocations: "StreamParsing allocated less often than PartialJSONDecoder on both documents at both read frequencies."
};
