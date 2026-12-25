export type SeriesID = "raw" | "typed";

export interface Series {
  id: SeriesID;
  name: string;
  /** The word printed beside each bar's value. */
  tag: string;
  description: string;
}

export interface Payload {
  name: string;
  note: string;
  /** The benchmark name, without its `- bulk` suffix. */
  row: string;
  values: Partial<Record<SeriesID, number>>;
}

export interface Benchmarks {
  unit: string;
  machine: string;
  recorded: string;
  statistic: string;
  series: Series[];
  payloads: Payload[];
}

export interface Bar {
  series: Series;
  value: number;
  /** Length as a percentage of the axis. */
  percent: number;
}

export interface Group {
  payload: Payload;
  bars: Bar[];
}

export interface Scale {
  max: number;
  ticks: number[];
}

/** A zero-based axis whose step is 1, 2 or 5 times a power of ten. */
export function niceScale(largest: number, intervals = 4): Scale {
  if (!(largest > 0)) return { max: 1, ticks: [0, 1] };
  const rough = largest / intervals;
  const power = 10 ** Math.floor(Math.log10(rough));
  const step = ([1, 2, 5].find((m) => m * power >= rough) ?? 10) * power;
  const count = Math.ceil(largest / step);
  return { max: count * step, ticks: Array.from({ length: count + 1 }, (_, i) => i * step) };
}

export function percentOf(value: number, scale: Scale): number {
  return (value / scale.max) * 100;
}

/** The chart's groups in file order. A series with no value has no bar. */
export function chartGroups(data: Benchmarks): { groups: Group[]; scale: Scale } {
  const scale = niceScale(Math.max(0, ...data.payloads.flatMap((p) => Object.values(p.values))));
  const groups = data.payloads.map((payload) => ({
    payload,
    bars: data.series.flatMap((series) => {
      const value = payload.values[series.id];
      return value === undefined ? [] : [{ series, value, percent: percentOf(value, scale) }];
    })
  }));
  return { groups, scale };
}

export function formatValue(value: number): string {
  return value.toLocaleString("en-US");
}

/** What a figure on the chart measures. */
export function explanation({ unit }: Benchmarks): string {
  return `Each bar is how many megabytes of JSON the parser gets through in a second, so longer is faster and 1,000 ${unit} is 1 GB/s. Each payload is a whole document, parsed with the raw parser, with the typed layer on top, or both.`;
}

export function caption(data: Benchmarks): string {
  return `${data.machine}, recorded ${data.recorded}. Whole document in one call; ${data.statistic}.`;
}

export interface Headline {
  value: number;
  payload: Payload;
  series: Series;
}

/**
 * The two numbers the hero quotes: the first payload's typed figure, since the file leads with
 * the general-payload baseline, and the largest figure in the file.
 */
export function headlines(data: Benchmarks): Headline[] {
  const out: Headline[] = [];
  const typed = data.series.find((s) => s.id === "typed");
  const first = data.payloads[0];
  if (typed && first?.values.typed !== undefined) out.push({ value: first.values.typed, payload: first, series: typed });
  let best: Headline | undefined;
  for (const payload of data.payloads) {
    for (const series of data.series) {
      const value = payload.values[series.id];
      if (value !== undefined && (best === undefined || value > best.value)) best = { value, payload, series };
    }
  }
  if (best && !out.some((h) => h.payload === best.payload && h.series === best.series)) out.push(best);
  return out;
}
