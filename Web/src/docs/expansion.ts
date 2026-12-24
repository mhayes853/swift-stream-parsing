import expansion from "./Person.expansion.swift?raw";
import input from "./Person.swift?raw";

// The `Basic` snapshot in Tests/StreamParsingMacrosTests/StreamParseableMacroTests.swift, copied
// whole. sources.test.ts fails when the two differ.
export const MACRO_INPUT = input.trimEnd();
export const MACRO_EXPANSION = expansion.trimEnd();

const PARTIAL_START = "  struct Partial:";
const PARTIAL_END = "    private static let _streamInitialValueTemplate";

// The stored members and initializer of `Partial`: what a reader of a partial uses.
export function partialExcerpt(source: string): string {
  const start = source.indexOf(PARTIAL_START);
  const end = source.indexOf(PARTIAL_END, start);
  if (start === -1 || end === -1) throw new Error("the expansion no longer has the excerpted lines");
  return source
    .slice(start, end)
    .trimEnd()
    .split("\n")
    .map((line) => line.replace(/^ {2}/, ""))
    .join("\n");
}
