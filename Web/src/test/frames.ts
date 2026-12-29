import { act } from "@testing-library/react";
import { vi } from "vitest";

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
    get pending() {
      return callback !== null;
    }
  };
}
