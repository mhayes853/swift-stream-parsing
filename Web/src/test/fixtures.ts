import { readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";
import { vi } from "vitest";
import type { TraceBundle, VizKind } from "../types";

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

export const traces = JSON.parse(generated("traces.json")) as TraceBundle;

// Every kind `src/viz` draws, in the shape `Visualization.test.tsx` reads. The record makes a kind
// missing from here, or no longer in `VizKind`, a type error.
const kinds: Record<VizKind, true> = {
  stringRun: true,
  whitespace: true,
  containers: true,
  structuralBlocks: true,
  number: true,
  movemask: true,
  whitespaceTable: true,
  numberTable: true,
  utf8: true,
  escapes: true,
  sinkCalls: true,
  dispositions: true,
  skipRun: true,
  skipBlocks: true,
  keyMatch: true,
  fieldTable: true,
  frames: true,
  schemaRouting: true,
  streamString: true,
  collections: true,
  views: true
};
export const pipeline = {
  nodes: (Object.keys(kinds) as VizKind[]).map((viz): { viz: VizKind | null } => ({ viz }))
};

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
