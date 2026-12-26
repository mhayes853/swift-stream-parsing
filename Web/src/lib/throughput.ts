import data from "../../content/benchmarks.json";

export const metrics = {
  decode: "Decoding",
  time: "Stream time",
  allocations: "Allocations"
};
export type Metric = keyof typeof metrics;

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
  const decode = metric === "decode";
  const rows = decode
    ? data.payloads.map(({ name, note, decode }) => ({ name, note, values: decode }))
    : data.streams.map(({ name, schedule, ...values }) => ({ name, note: `Read ${schedule}`, values: values[metric] }));
  const series = decode ? data.decoders : data.consumers;
  // Streaming spans four orders of magnitude. Use points on a log axis so close
  // observations are distinguishable without suggesting a length from zero.
  const ticks = {
    decode: [0, 500, 1000, 1500, 2000, 2500],
    time: [10, 100, 1000, 10000, 100000, 1000000, 10000000],
    allocations: [100, 1000, 10000, 100000, 1000000]
  }[metric];
  const scale = decode ? (v: number) => v : Math.log10;
  const start = scale(ticks[0]);
  const range = scale(ticks[ticks.length - 1]) - start;
  const position = (v: number) => (100 * (scale(v) - start)) / range;
  const format = metric === "time" ? formatTime : formatValue;
  return {
    series,
    ticks: ticks.map((value) => ({
      position: position(value),
      label: metric === "allocations" ? compactCount(value) : format(value)
    })),
    rows: rows.map(({ name, note, values }) => ({
      name: name.replace("workspace edit tool call", "workspace edits"),
      note,
      points: values.map((value, index) => ({ name: series[index], label: format(value), position: position(value) }))
    }))
  };
}

export const headlines = data.payloads.filter(({ name }) => name === "Twitter" || name === "LLM message")
  .map(({ name, decode }) => ({ name, value: decode[data.decoders.indexOf("StreamParsing")] }));

const wins = data.payloads.filter(({ decode }) => decode[0] > Math.max(...decode.slice(1))).length;
const slowest = Math.max(...data.streams.flatMap(({ time }) => time.slice(0, 2)));
export const summaries = {
  decode: `StreamParsing had the highest throughput on ${wins} of ${data.payloads.length} payloads. All three decoders produced the same Swift values.`,
  time: `Across both documents and read schedules, the slowest StreamParsing median was ${formatTime(slowest)} per document.`,
  allocations: "StreamParsing allocated less often than PartialJSONDecoder on both documents at both read frequencies."
};
