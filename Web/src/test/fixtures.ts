import { readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";
import { vi } from "vitest";
import type { WalkthroughTrace } from "../walkthrough/types";

const files = Object.fromEntries(
  Object.entries(
    import.meta.glob<string>("../../generated/**/*", { query: "?raw", import: "default", eager: true })
  ).map(([path, text]) => [path.replace("../../generated/", ""), text])
);

function generated(name: string): string {
  const text = files[name];
  if (text === undefined) throw new Error(`no generated file ${name}`);
  return text;
}

/** The committed recording, so a test fails when a regenerated trace breaks a view. */
export const walkthrough = JSON.parse(generated("walkthrough.json")) as WalkthroughTrace;

// The library's own Swift and C, as text for the highlighter's round-trip test. Read from disk
// because Vite does not import files from outside its root.
const library = join(import.meta.dirname, "../../../Sources");
export const sources = {
  sources: Object.fromEntries(
    ["StreamParsingCore", "StreamParsingShims"]
      .flatMap((target) => readdirSync(join(library, target), { recursive: true, encoding: "utf8" })
        .map((file) => join(target, file)))
      .filter((file) => /\.(swift|c|h)$/.test(file))
      .sort()
      .map((file) => [
        file,
        [
          {
            qualifiedName: file,
            kind: file.endsWith(".swift") ? "file" : "c-file",
            code: readFileSync(join(library, file), "utf8")
          }
        ]
      ])
  )
};

export function serveGenerated(fail: (path: string) => boolean = () => false) {
  const fetchStub = vi.fn(async (input: string | URL | Request) => {
    const path = new URL(input instanceof Request ? input.url : input).pathname.slice(1);
    if (fail(path)) return new Response("", { status: 500, statusText: "Server Error" });
    try {
      return new Response(generated(decodeURIComponent(path)), { status: 200 });
    } catch {
      return new Response("", { status: 404, statusText: "Not Found" });
    }
  });
  vi.stubGlobal("fetch", fetchStub);
  return fetchStub;
}
