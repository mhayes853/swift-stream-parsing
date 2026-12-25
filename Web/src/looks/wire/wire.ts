import { type Benchmarks, chartGroups, formatValue } from "../../lib/throughput";

// The line the page arrives over: its speeds, what the ticker carries, and how the ticker moves.

/** The line speeds on the dial. A character on a serial line is ten bits: a start bit, eight
 *  of data and a stop bit, so the rate in characters a second is a tenth of the baud. */
export const BAUDS = [
  { baud: 300, label: "300" },
  { baud: 1200, label: "1200" },
  { baud: 9600, label: "9600" },
  { baud: 56000, label: "56K" }
] as const;

export const DEFAULT_BAUD = 1;

export const charactersPerSecond = (baud: number) => baud / 10;

export interface TickerItem {
  name: string;
  tag: string;
  value: string;
}

/** What the ticker carries: every figure in the throughput chart, in the chart's order. */
export function tickerItems(data: Benchmarks): TickerItem[] {
  return chartGroups(data).groups.flatMap(({ payload, bars }) =>
    bars.map(({ series, value }) => ({ name: payload.name, tag: series.tag, value: formatValue(value) }))
  );
}

/** How far the ticker has run `ms` later: its own pace plus the page's scroll velocity, both in
 *  pixels a second, wrapped to the width of one copy of its content. Scrolling up runs it back. */
export function tickerStep(offset: number, ms: number, velocity: number, width: number, pace = 46): number {
  if (width <= 0) return 0;
  const next = (offset + ((pace + velocity * 0.55) * ms) / 1000) % width;
  return next < 0 ? next + width : next;
}

/** A byte count with thousands separators and a fixed width, as a counter shows it. */
export function counter(bytes: number, places = 6): string {
  const text = String(Math.max(Math.round(bytes), 0)).padStart(places, "0");
  return text.replace(/\B(?=(\d{3})+(?!\d))/g, ",");
}
