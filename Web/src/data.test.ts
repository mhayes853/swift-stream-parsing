import { describe, expect, it } from "vitest";
import { loadJSON } from "./data";
import { serveGenerated } from "./test/fixtures";
import type { TraceBundle } from "./types";

describe("loadJSON", () => {
  it("fetches the file relative to the document", async () => {
    const fetch = serveGenerated();
    const traces = await loadJSON<TraceBundle>("traces.json");
    expect(traces).toBeTypeOf("object");
    expect(String(fetch.mock.calls[0][0])).toBe(new URL("traces.json", document.baseURI).href);
  });

  it("says which file failed and how", async () => {
    serveGenerated((path) => path === "traces.json");
    await expect(loadJSON("traces.json")).rejects.toThrow("traces.json: 500 Server Error");
  });
});
