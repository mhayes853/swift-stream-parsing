import { render, screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { expect, it } from "vitest";
import { chart, metrics, type Metric } from "../lib/throughput";
import { ThroughputChart } from "./ThroughputChart";

function checkChart(container: HTMLElement, metric: Metric, limit?: number) {
  const { series, rows } = chart(metric);
  const table = within(screen.getByRole("table"));
  expect(table.getAllByRole("columnheader").map((c) => c.textContent)).toEqual(["Payload", ...series]);
  const groups = container.querySelectorAll(".throughput-group");
  expect(groups).toHaveLength(limit ?? rows.length);
  expect(table.getAllByRole("rowheader")).toHaveLength(groups.length);
  groups.forEach((group, i) => {
    const { name, note, points } = rows[i];
    const row = table.getByRole("rowheader", { name: `${name}, ${note}` }).closest("tr")!;
    const labels = points.map((p) => p.label);
    expect(within(row).getAllByRole("cell").map((c) => c.textContent)).toEqual(labels);
    expect([...group.querySelectorAll("b")].map((b) => b.textContent)).toEqual(labels);
    expect([...group.querySelectorAll(".series-name")].map((s) => s.textContent)).toEqual(series);
    expect(group.querySelectorAll(metric === "decode" ? ".chart-bar" : ".chart-point")).toHaveLength(series.length);
  });
}

it("expands all decoding rows and collapses them again", async () => {
  const user = userEvent.setup();
  const { container } = render(<ThroughputChart />);
  expect(screen.getByRole("region", { name: "End-to-end benchmarks" })).toBeInTheDocument();
  expect(screen.getByRole("table", { name: /MB\/s/ })).toBeInTheDocument();
  checkChart(container, "decode", 4);
  const expand = screen.getByRole("button", { name: /Show all/ });
  await user.click(expand);
  expect(expand).toHaveAttribute("aria-expanded", "true");
  checkChart(container, "decode");
  await user.click(expand);
  checkChart(container, "decode", 4);
});

it("switches between measured times and allocation counts with their own context", async () => {
  const user = userEvent.setup();
  const { container } = render(<ThroughputChart />);
  for (const metric of ["time", "allocations"] as const) {
    const button = screen.getByRole("button", { name: metrics[metric] });
    await user.click(button);
    expect(button).toHaveAttribute("aria-pressed", "true");
    expect(screen.getByText(/Lower is better · Log scale/)).toBeInTheDocument();
    expect(screen.queryByText(/Show all/)).toBeNull();
    checkChart(container, metric);
    if (metric === "time") expect(screen.getByText(/3 timing samples/)).toBeInTheDocument();
    else expect(screen.getByText(/separate build/)).toBeInTheDocument();
  }
});
