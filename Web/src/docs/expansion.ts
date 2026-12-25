import expansion from "./Person.expansion.swift?raw";
import input from "./Person.swift?raw";

// The `Basic` snapshot in Tests/StreamParsingMacrosTests/StreamParseableMacroTests.swift. The
// input is copied whole. The expansion is the snapshot's code with the lines broken for reading
// and comments added: sources.test.ts fails when `tokens(code(…))` of the two differ.
export const MACRO_INPUT = input.trimEnd();
export const MACRO_EXPANSION = expansion.trimEnd();

// The longest line the expansion is shown with, and the longest a comment in it runs to. Code
// scrolls sideways on a phone. A comment is prose, so it is kept to what a phone 390 points wide shows.
export const EXPANSION_COLUMNS = 80;
export const COMMENT_COLUMNS = 42;

// `source` without its comments. Only a comment on a line of its own is one: the snapshot has
// none, so a `//` after code stays and fails the comparison.
export function code(source: string): string {
  return source
    .split("\n")
    .filter((line) => !/^\s*\/\//.test(line))
    .join("\n");
}

// `source` with its layout removed: white space survives only between two words, where it
// separates them. Two sources with the same result differ in line breaks and indentation alone.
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
