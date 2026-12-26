import { act } from "@testing-library/react";
import { vi } from "vitest";

/** Stands in for the browser's frames. Nothing runs until `run(ms)` plays that much time through
 *  whatever loop is waiting, in steps no longer than a frame may be. */
export function frames() {
  let callback: FrameRequestCallback | null = null;
  let now = 0;
  vi.stubGlobal("requestAnimationFrame", (next: FrameRequestCallback) => ((callback = next), 1));
  vi.stubGlobal("cancelAnimationFrame", () => (callback = null));
  const frame = (dt: number) => {
    now += dt;
    const due = callback;
    callback = null;
    if (due) act(() => due(now));
  };
  return {
    run(time: number) {
      frame(0);
      for (let left = time; left > 0; left -= 50) frame(Math.min(left, 50));
    },
    /** Whether a loop is waiting for its next frame. */
    get pending() {
      return callback !== null;
    }
  };
}
