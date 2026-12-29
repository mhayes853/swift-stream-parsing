import expansion from "./Person.expansion.swift?raw";
import input from "./Person.swift?raw";

// The `Basic` snapshot in Tests/StreamParsingMacrosTests/StreamParseableMacroTests.swift. The
// input is copied whole. The expansion is the snapshot's code with the lines broken for reading
// and comments added: sources.test.ts fails when `tokens(code(…))` of the two differ.
export const MACRO_INPUT = input.trimEnd();
export const MACRO_EXPANSION = expansion.trimEnd();

// Code scrolls sideways on a phone; a comment is prose and has to fit one 390 points wide.
export const EXPANSION_COLUMNS = 80;
export const COMMENT_COLUMNS = 42;

// Only a comment on a line of its own is taken out: the snapshot has none, so a `//` after code
// stays and fails the comparison.
export function code(source: string): string {
  return source
    .split("\n")
    .filter((line) => !/^\s*\/\//.test(line))
    .join("\n");
}

// White space survives only between two words, where it separates them, so two sources with the
// same result differ in line breaks and indentation alone.
export function tokens(source: string): string {
  return source
    .trim()
    .replace(/\s+/g, " ")
    .replace(/ ?([^\w ]) ?/g, "$1");
}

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
