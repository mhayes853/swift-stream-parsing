import { act, fireEvent, render, renderHook, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { describe, expect, it, vi } from "vitest";
import { serveGenerated, walkthrough as trace } from "../test/fixtures";
import { Walkthrough, WalkthroughPlayer } from "./Walkthrough";
import { SWAP_MS, swapMs } from "./lib/swap";
import { useTrace } from "./useTrace";

const position = () => screen.getByText(/^\d+ \/ \d+$/).textContent!;
const value = () => within(screen.getByRole("region", { name: "Value" }));

describe("useTrace", () => {
  it("loads the recording", async () => {
    serveGenerated();
    const { result } = renderHook(() => useTrace());
    expect(result.current).toEqual({ trace: null, failure: null });
    await waitFor(() => expect(result.current.trace).toEqual(trace));
  });

  it("reports a recording that cannot be loaded", async () => {
    serveGenerated(() => true);
    const { result } = renderHook(() => useTrace());
    await waitFor(() => expect(result.current.failure).toContain("walkthrough.json: 500"));
    expect(result.current.trace).toBeNull();
  });
});

describe("Walkthrough", () => {
  it("opens on the first parse call", () => {
    render(<Walkthrough trace={trace} failure={null} />);
    expect(screen.getByRole("heading", { name: `parse() call 1 of ${trace.chunks.length}` })).toBeInTheDocument();
    expect(screen.getByText(`${trace.chunks[0].length} of ${trace.bytes.length} bytes arrived`)).toBeInTheDocument();
  });

  it("is marked busy until the recording is in", () => {
    const { container } = render(<Walkthrough trace={null} failure={null} />);
    expect(container.querySelector(".walkthrough")).toHaveAttribute("aria-busy", "true");
  });

  it("says so when the recording cannot be loaded", () => {
    render(<Walkthrough trace={null} failure="walkthrough.json: 500" />);
    expect(screen.getByRole("alert")).toHaveTextContent("walkthrough.json: 500");
  });
});

describe("WalkthroughPlayer", () => {
  it("switches between following the bytes and the full input without moving the player", () => {
    const { container } = render(<WalkthroughPlayer trace={trace} />);
    const tape = container.querySelector<HTMLElement>(".wt-tape-bytes")!;
    const first = tape.firstElementChild!;
    expect(first).toHaveAttribute("data-hex", "7B");
    expect(tape.style.getPropertyValue("--wt-focus")).toBe("0");
    fireEvent.click(screen.getByRole("button", { name: "Next step" }));
    expect(tape.style.getPropertyValue("--wt-focus")).toBe("0.5");
    const beat = position();
    fireEvent.click(screen.getByRole("button", { name: "All bytes" }));
    expect(first).not.toHaveAttribute("data-hex");
    fireEvent.click(screen.getByRole("button", { name: "Follow" }));
    expect(tape.firstElementChild).toBe(first);
    expect(tape.style.getPropertyValue("--wt-focus")).toBe("0.5");
    expect(position()).toBe(beat);
  });

  it("steps forward and back one beat at a time", async () => {
    const user = userEvent.setup();
    render(<WalkthroughPlayer trace={trace} />);
    expect(position()).toMatch(/^1 \//);
    await user.click(screen.getByRole("button", { name: "Next step" }));
    expect(position()).toMatch(/^2 \//);
    expect(screen.getByRole("heading", { level: 2 })).toHaveTextContent("Object opens");
    expect(within(screen.getByRole("region", { name: "Sink" })).getByText("beginObject()")).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Previous step" }));
    expect(position()).toMatch(/^1 \//);
  });

  it("starts with nothing written and ends with the whole value", async () => {
    render(<WalkthroughPlayer trace={trace} />);
    expect(value().getAllByText("nil").length).toBe(trace.model.members.filter((m) => m.kind !== "object").length);
    const scrubber = screen.getByRole("slider", { name: "Position in the parse" });
    // The last beat: `finish()`.
    fireEvent.change(scrubber, { target: { value: (scrubber as HTMLInputElement).max } });
    expect(screen.getByRole("heading", { level: 2 })).toHaveTextContent("finish()");
    expect(value().queryByText("nil")).toBeNull();
    expect(value().getByText("0.9876543210987654")).toBeInTheDocument();
    expect(screen.getByText(`${trace.bytes.length} of ${trace.bytes.length} bytes arrived`)).toBeInTheDocument();
    // The last beat prints the value the recording ended on.
    expect(screen.getByRole("status")).toHaveTextContent(trace.result);
  });

  it("lights the call a step makes, the feed and the field it wrote, and keeps the log on a quiet step", async () => {
    const user = userEvent.setup();
    const number = trace.steps.find((each) => each.calls[0]?.wrote === "id")!;
    const { container } = render(<WalkthroughPlayer trace={trace} start={{ step: number.index, scene: number.scenes.length - 1 }} />);
    const sink = within(screen.getByRole("region", { name: "Sink" }));
    expect(sink.getAllByRole("listitem")[0]).toHaveClass("now");
    expect(sink.getAllByRole("listitem")[0]).toHaveTextContent('number("4821")→ id');
    expect(container.querySelector(".wt-feed")).toHaveClass("on");
    expect([...container.querySelectorAll(".wt-field.chg .wt-field-key")].map((key) => key.textContent)).toEqual(["id"]);
    // The comma after it calls nothing.
    await user.click(screen.getByRole("button", { name: "Next token" }));
    expect(sink.getByText("no call in this step")).toBeInTheDocument();
    expect(sink.getAllByRole("listitem")[0]).toHaveTextContent('number("4821")');
    expect(container.querySelector(".wt-calls .now, .wt-feed.on, .wt-field.chg")).toBeNull();
  });

  it("plays at the chosen speed", () => {
    vi.useFakeTimers();
    render(<WalkthroughPlayer trace={trace} />);
    const speeds = within(screen.getByRole("group", { name: "Speed" }));
    expect(speeds.getByRole("button", { name: "1 times speed" })).toHaveAttribute("aria-pressed", "true");
    fireEvent.click(speeds.getByRole("button", { name: "4 times speed" }));
    fireEvent.click(screen.getByRole("button", { name: "Play" }));
    // A beat of the overview lasts 1.5 s at 1×, so 400 ms is only enough at 4×.
    act(() => void vi.advanceTimersByTime(400));
    expect(position()).toMatch(/^2 \//);
    fireEvent.click(screen.getByRole("button", { name: "Pause" }));
  });

  it("moves from one explanation to the next rather than cutting", () => {
    vi.useFakeTimers();
    const { container } = render(<WalkthroughPlayer trace={trace} />);
    const first = screen.getByRole("heading", { level: 2 }).textContent;
    fireEvent.click(screen.getByRole("button", { name: "Next step" }));
    // The explanation that was there is still drawn, leaving; only the new one is announced.
    const leaving = [...container.querySelectorAll(".wt-stage .wt-swap-item.out")];
    expect(leaving.map((item) => item.querySelector("h2")?.textContent).filter(Boolean)).toEqual([first]);
    expect(screen.getByRole("heading", { level: 2 })).toHaveTextContent("Object opens");
    expect(container.querySelector(".wt-swap-note")).toHaveAttribute("aria-live", "polite");
    act(() => void vi.advanceTimersByTime(SWAP_MS));
    expect(container.querySelector(".wt-swap-item.out")).toBeNull();
    // Going back, it leaves the other way.
    fireEvent.click(screen.getByRole("button", { name: "Previous step" }));
    expect(container.querySelector<HTMLElement>(".wt-stage .wt-swap")!.style.getPropertyValue("--wt-way")).toBe("-1");
  });

  it("changes faster when it is played faster", () => {
    const { container } = render(<WalkthroughPlayer trace={trace} />);
    const time = () => parseFloat(container.querySelector<HTMLElement>(".walkthrough")!.style.getPropertyValue("--wt-swap"));
    expect(time()).toBe(SWAP_MS);
    fireEvent.click(screen.getByRole("button", { name: "4 times speed" }));
    expect(time()).toBe(swapMs(1500 / 4));
  });

  it("keeps a scene's drawing in place while it steps through its frames", async () => {
    const user = userEvent.setup();
    const { container } = render(<WalkthroughPlayer trace={trace} start={{ step: 38, scene: 0, frame: 0 }} />);
    const drawing = container.querySelector(".wt-swap-drawing > .wt-swap-item")!;
    await user.click(screen.getByRole("button", { name: "Next step" }));
    expect(screen.getByLabelText(/^frame 2 of/)).toBeInTheDocument();
    expect(container.querySelector(".wt-swap-drawing > .wt-swap-item.out")).toBeNull();
    expect(container.querySelector(".wt-swap-drawing > .wt-swap-item")).toBe(drawing);
    // The note is the frame's, so it does change.
    expect(container.querySelector(".wt-swap-note > .wt-swap-item.out")).not.toBeNull();
  });

  it("staggers the bytes of the chunk that just arrived", () => {
    const { container } = render(<WalkthroughPlayer trace={trace} />);
    const arriving = [...container.querySelectorAll<HTMLElement>(".wt-byte.arriving")];
    expect(arriving).toHaveLength(trace.chunks[0].length);
    expect(arriving.map((cell) => cell.style.getPropertyValue("--i"))).toEqual(arriving.map((_, i) => String(i)));
  });

  it("keeps its place when stepping in and out of the instructions", async () => {
    const user = userEvent.setup();
    render(<WalkthroughPlayer trace={trace} start={{ step: 38, scene: 0 }} />);
    const title = screen.getByRole("heading", { level: 2 }).textContent;
    expect(title).toBe("Skipped value");
    await user.click(screen.getByRole("button", { name: "Instructions" }));
    expect(screen.getByRole("heading", { level: 2 })).toHaveTextContent(title!);
    expect(screen.getByLabelText(/^frame 1 of/)).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Tokens" }));
    expect(screen.getByRole("heading", { level: 2 })).toHaveTextContent(title!);
  });

  it("opens stepped in at the frame a link names", () => {
    render(<WalkthroughPlayer trace={trace} start={{ step: 38, scene: 0, frame: 2 }} />);
    expect(screen.getByRole("button", { name: "Instructions" })).toHaveAttribute("aria-pressed", "true");
    expect(screen.getByLabelText(/^frame 3 of/)).toBeInTheDocument();
  });

  it("jumps to the step that consumes a clicked byte", async () => {
    const user = userEvent.setup();
    const { container } = render(<WalkthroughPlayer trace={trace} />);
    const step = trace.steps.find((s) => s.kind === "number" && !s.cut)!;
    await user.click(container.querySelector(`[data-offset="${step.offset}"]`)!);
    expect(screen.getByRole("heading", { level: 2 })).toHaveTextContent(`Number ${step.label}`);
  });

  it("moves with the arrow keys and offers each kernel of a step as a tab", async () => {
    const user = userEvent.setup();
    render(<WalkthroughPlayer trace={trace} start={{ step: 4, scene: 0 }} />);
    const tabs = within(screen.getByRole("group", { name: "Kernels that ran" })).getAllByRole("button");
    expect(tabs).toHaveLength(trace.steps[4].scenes.length);
    await user.click(tabs[1]);
    expect(tabs[1]).toHaveAttribute("aria-pressed", "true");
    const before = position();
    await user.keyboard("{ArrowRight}");
    await waitFor(() => expect(position()).not.toBe(before));
  });
});
