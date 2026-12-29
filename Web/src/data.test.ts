import { describe, expect, it } from "vitest";
import { loadJSON } from "./data";
import { serveGenerated } from "./test/fixtures";

describe("loadJSON", () => {
  it("fetches the file relative to the document", async () => {
    const fetch = serveGenerated();
    const trace = await loadJSON<object>("walkthrough.json");
    expect(trace).toBeTypeOf("object");
    expect(String(fetch.mock.calls[0][0])).toBe(new URL("walkthrough.json", document.baseURI).href);
  });

  it("says which file failed and how", async () => {
    serveGenerated((path) => path === "walkthrough.json");
    await expect(loadJSON("walkthrough.json")).rejects.toThrow("walkthrough.json: 500 Server Error");
  });
});
