import expansion from "./Person.expansion.swift?raw";
import input from "./Person.swift?raw";

// `Basic` snapshot from StreamParseableMacroTests.swift; `sources.test.ts` verifies
// `tokens(code(MACRO_EXPANSION))` matches the snapshot verbatim.
export const MACRO_INPUT = input.trimEnd();
export const MACRO_EXPANSION = expansion.trimEnd();

// Code scrolls sideways on a phone; a comment is prose and has to fit one 390 points wide.
export const EXPANSION_COLUMNS = 80;
export const COMMENT_COLUMNS = 42;

// Strips only full-line comments so accidental trailing comments fail the snapshot test.
export function code(source: string): string {
  return source
    .split("\n")
    .filter((line) => !/^\s*\/\//.test(line))
    .join("\n");
}

// Normalizes whitespace except between adjacent word tokens to compare independent of layout.
export function tokens(source: string): string {
  return source
    .trim()
    .replace(/\s+/g, " ")
    .replace(/ ?([^\w ]) ?/g, "$1");
}

const PARTIAL_START = "  struct Partial:";
const PARTIAL_END = "    private static let _streamInitialValueTemplate";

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
