import { render, screen, within } from "@testing-library/react";
import { expect, it } from "vitest";
import benchmarks from "../../content/benchmarks.json";
import { type Benchmarks, explanation, formatValue } from "../lib/throughput";
import { ThroughputChart } from "./ThroughputChart";

const data = benchmarks as Benchmarks;

it("draws a labelled bar for every recorded value", () => {
  const { container } = render(<ThroughputChart />);
  const groups = [...container.querySelectorAll<HTMLElement>(".throughput-group")];
  expect(groups).toHaveLength(data.payloads.length);
  data.payloads.forEach((payload, i) => {
    expect(within(groups[i]).getByText(payload.name)).toBeInTheDocument();
    const labels = [...groups[i].querySelectorAll(".throughput-value")].map((e) => e.textContent);
    expect(labels).toEqual(
      data.series
        .filter((s) => payload.values[s.id] !== undefined)
        .map((s) => `${formatValue(payload.values[s.id]!)} MB/s ${s.tag}`)
    );
  });
  expect(container.querySelector(".throughput-axis")).toHaveTextContent(data.unit);
});

it("gives screen readers the same values as a table", () => {
  render(<ThroughputChart />);
  const table = screen.getByRole("table", { name: `Throughput in ${data.unit}` });
  for (const payload of data.payloads) {
    const row = within(table).getByRole("rowheader", { name: `${payload.name}: ${payload.note}` }).closest("tr")!;
    expect(within(row).getAllByRole("cell").map((c) => c.textContent)).toEqual(
      data.series.map((s) => (payload.values[s.id] === undefined ? "Not recorded" : formatValue(payload.values[s.id]!)))
    );
  }
});

it("names the machine, the date and both series", () => {
  render(<ThroughputChart />);
  expect(screen.getByRole("region", { name: "Throughput" })).toBeInTheDocument();
  expect(screen.getByText(new RegExp(`${data.machine}, recorded ${data.recorded}`))).toBeInTheDocument();
  for (const series of data.series) {
    const entries = screen.getAllByRole("listitem").map((e) => e.textContent);
    expect(entries).toContain(`${series.name}: ${series.description}`);
  }
});

it("says what the figures measure", () => {
  render(<ThroughputChart />);
  expect(screen.getByRole("heading", { name: "Parses Gigabytes per second." })).toBeInTheDocument();
  expect(screen.getByText(explanation(data))).toBeInTheDocument();
});

it("runs the bars out once, with no control for it", () => {
  const { container } = render(<ThroughputChart />);
  expect(container.querySelector(".throughput-chart")).toHaveAttribute("data-run", "true");
  expect(screen.queryByRole("button")).toBeNull();
});
