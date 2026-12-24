import { act, fireEvent, render, screen, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import benchmarks from "../../../content/benchmarks.json";
import { receive, resendStream, setStreamRate, useStream } from "../../fx/stream";
import { demoValue } from "../../home/demo";
import type { Benchmarks } from "../../lib/throughput";
import { formatValue } from "../../lib/throughput";
import { walkthrough as trace } from "../../test/fixtures";
import { frames } from "../../test/frames";
import { media } from "../../test/setup";
import { valueRows, valueText } from "../../walkthrough/lib/describe";
import { Hud } from "./Hud";
import { Ticker } from "./Ticker";
import { BAUDS, DEFAULT_BAUD, charactersPerSecond, counter, tickerItems, tickerStep } from "./wire";
import { WireDemo } from "./WireDemo";

const data = benchmarks as Benchmarks;
const total = trace.bytes.length;
const rate = charactersPerSecond(BAUDS[DEFAULT_BAUD].baud);

describe("the line", () => {
  it("carries a tenth as many characters a second as its baud", () => {
    expect(charactersPerSecond(300)).toBe(30);
    expect(BAUDS.map((each) => each.baud)).toEqual([...BAUDS.map((each) => each.baud)].sort((a, b) => a - b));
  });

  it("counts bytes at a fixed width", () => {
    expect(counter(0)).toBe("000,000");
    expect(counter(1284)).toBe("001,284");
    expect(counter(1234567)).toBe("1,234,567");
  });
});

describe("the ticker", () => {
  it("carries every figure in the chart, as the chart prints it", () => {
    const items = tickerItems(data);
    const figures = data.payloads.flatMap((payload) => Object.values(payload.values));
    expect(items).toHaveLength(figures.length);
    expect(items.map((item) => item.value).sort()).toEqual(figures.map(formatValue).sort());
    expect(items[0].name).toBe(data.payloads[0].name);
  });

  it("runs at its own pace, faster with the scroll and backwards against it, and wraps", () => {
    expect(tickerStep(0, 1000, 0, 500, 40)).toBe(40);
    expect(tickerStep(0, 1000, 1000, 5000, 40)).toBeGreaterThan(400);
    expect(tickerStep(100, 1000, -1000, 5000, 40)).toBeGreaterThan(4000);
    expect(tickerStep(490, 1000, 0, 500, 40)).toBe(30);
    expect(tickerStep(10, 1000, 0, 0)).toBe(0);
  });

  it("names the section it opens and shows each figure twice, so the run can wrap", () => {
    const { container } = render(<Ticker label="Throughput" />);
    expect(screen.getByText("Throughput")).toBeInTheDocument();
    expect(container.querySelectorAll(".wire-ticker-item")).toHaveLength(tickerItems(data).length * 2);
  });
});

describe("Hud", () => {
  function Rate() {
    return <output>{String(useStream().rate)}</output>;
  }

  it("sets the rate the page arrives at, and gives it back when it goes", () => {
    const { unmount } = render(
      <>
        <Hud />
        <Rate />
      </>
    );
    expect(screen.getByRole("status")).toHaveTextContent(String(rate));
    const speeds = within(screen.getByRole("group", { name: "Line speed" }));
    expect(speeds.getByRole("button", { name: "1200 baud" })).toHaveAttribute("aria-pressed", "true");
    fireEvent.click(speeds.getByRole("button", { name: "300 baud" }));
    expect(speeds.getByRole("button", { name: "300 baud" })).toHaveAttribute("aria-pressed", "true");
    expect(screen.getByRole("status")).toHaveTextContent("30");
    unmount();
    render(<Rate />);
    expect(screen.getByRole("status")).toHaveTextContent("null");
  });

  it("counts the text that has arrived, and starts again when the page is resent", () => {
    render(<Hud />);
    const line = screen.getByRole("complementary", { name: "Line" });
    act(() => resendStream());
    act(() => receive(1284));
    expect(line).toHaveTextContent("001,284");
    fireEvent.click(screen.getByRole("button", { name: "Resend page" }));
    act(() => receive(5));
    expect(line).toHaveTextContent("000,005");
  });

  it("offers nothing to resend when text does not arrive", () => {
    media.add("(prefers-reduced-motion: reduce)");
    render(<Hud />);
    expect(screen.queryByRole("button", { name: "Resend page" })).toBeNull();
    expect(screen.getByRole("group", { name: "Line speed" })).toBeInTheDocument();
    act(() => setStreamRate(null));
  });
});

describe("WireDemo", () => {
  const line = () => within(screen.getByRole("region", { name: "Bytes on the wire" }));
  const send = () => screen.getByRole("button", { name: /Hold to send/ });
  const shown = () => [...document.querySelectorAll(".wire-val:not(.sizer)")].map((cell) => cell.textContent);
  const valueAt = (arrived: number) =>
    valueRows(trace.model.members, demoValue(trace, arrived))
      .filter((row) => !row.container)
      .map((row) => valueText(row) ?? "nil");
  /** How long `bytes` bytes take on the line. */
  const ms = (bytes: number) => (bytes / rate) * 1000;

  it("is sent once by itself, a chunk at a time", () => {
    const clock = frames();
    render(<WireDemo trace={trace} />);
    expect(line().getByText(`0 / ${total} B`)).toBeInTheDocument();
    expect(screen.getByText("receiving")).toBeInTheDocument();
    clock.run(ms(trace.chunks[0].length) + 20);
    expect(line().getByText(`${trace.chunks[0].length} / ${total} B`)).toBeInTheDocument();
    expect(screen.getByText("chunk 1 ended, waiting for bytes")).toBeInTheDocument();
    clock.run(ms(total) + 9 * 520);
    expect(screen.getByText("end of transmission")).toBeInTheDocument();
    expect(clock.pending).toBe(false);
    expect(shown()).toEqual(valueAt(total));
  });

  it("sends for as long as the key is held, through the ends of chunks, and stalls where it is let go", () => {
    const clock = frames();
    render(<WireDemo trace={trace} />);
    fireEvent.click(screen.getByRole("button", { name: "Clear" }).closest("button")!);
    fireEvent.pointerDown(send(), { button: 0, pointerId: 1 });
    expect(screen.getByText("sending")).toBeInTheDocument();
    // Past the end of the first chunk with no wait: the reader is the line now.
    clock.run(ms(trace.chunks[0].length + 4.5));
    fireEvent.pointerUp(send(), { pointerId: 1 });
    const arrived = trace.chunks[0].length + 4;
    expect(line().getByText(`${arrived} / ${total} B`)).toBeInTheDocument();
    expect(screen.getByText(/^stalled (inside|between) .*, value readable$/)).toBeInTheDocument();
    expect(shown()).toEqual(valueAt(arrived));
    // Nothing more is sent without the key.
    clock.run(2000);
    expect(line().getByText(`${arrived} / ${total} B`)).toBeInTheDocument();
  });

  it("sends from the keyboard the same way, and a byte at a time", () => {
    const clock = frames();
    render(<WireDemo trace={trace} />);
    fireEvent.click(screen.getByRole("button", { name: "+1 byte" }));
    fireEvent.click(screen.getByRole("button", { name: "+1 byte" }));
    fireEvent.click(screen.getByRole("button", { name: "+1 byte" }));
    expect(line().getByText(`3 / ${total} B`)).toBeInTheDocument();
    expect(screen.getByText("stalled inside a key, value readable")).toBeInTheDocument();

    fireEvent.keyDown(send(), { key: " " });
    fireEvent.keyDown(send(), { key: " ", repeat: true });
    clock.run(ms(2.5));
    fireEvent.keyUp(send(), { key: " " });
    expect(line().getByText(`5 / ${total} B`)).toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "Clear" }));
    expect(screen.getByText("line idle")).toBeInTheDocument();
    expect(shown()).toEqual(valueAt(0));
  });

  it("sends at the line's speed", () => {
    const clock = frames();
    act(() => setStreamRate(30));
    render(<WireDemo trace={trace} />);
    clock.run(1000);
    expect(line().getByText(`${trace.chunks[0].length} / ${total} B`)).toBeInTheDocument();
    act(() => setStreamRate(null));
  });

  it("is drawn finished, with no key to hold, when nothing may move", () => {
    media.add("(prefers-reduced-motion: reduce)");
    render(<WireDemo trace={trace} />);
    expect(screen.getByText("end of transmission")).toBeInTheDocument();
    expect(shown()).toEqual(valueAt(total));
    expect(screen.queryByRole("button", { name: /Hold to send/ })).toBeNull();
    fireEvent.click(screen.getByRole("button", { name: "Clear" }));
    expect(line().getByText(`0 / ${total} B`)).toBeInTheDocument();
  });
});
