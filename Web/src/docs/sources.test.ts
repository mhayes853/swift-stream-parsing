import { readFileSync } from "node:fs";
import { expect, test } from "vitest";
import { code, COMMENT_COLUMNS, EXPANSION_COLUMNS, MACRO_EXPANSION, MACRO_INPUT, partialExcerpt, tokens } from "./expansion";
import * as snippets from "./snippets";

// vitest runs from Web/.
const read = (path: string) => readFileSync(`../${path}`, "utf8");

// The body of the first multi-line Swift string literal after `label`, with the closing
// delimiter's indentation removed as Swift does.
function literalAfter(source: string, label: string): string {
  const from = source.indexOf(label);
  if (from === -1) throw new Error(`no ${label}`);
  const match = /(#*)"""\n([\s\S]*?)\n([ ]*)"""\1/.exec(source.slice(from));
  if (!match) throw new Error(`no string literal after ${label}`);
  const [, , body, indent] = match;
  return body
    .split("\n")
    .map((line) => (line.startsWith(indent) ? line.slice(indent.length) : line))
    .join("\n");
}

const suite = read("Tests/StreamParsingMacrosTests/StreamParseableMacroTests.swift");
const basic = suite.slice(suite.indexOf("func `Basic`()"), suite.indexOf("func `Custom Member Keys`()"));

test("the macro input is the one the Basic snapshot expands", () => {
  expect(MACRO_INPUT).toBe(literalAfter(basic, "assertStreamParsingMacro {"));
});

const snapshot = literalAfter(basic, "expansion: {");

test("the expansion is the Basic snapshot, apart from line breaks and comments", () => {
  expect(tokens(code(MACRO_EXPANSION))).toBe(tokens(snapshot));
});

test("the comparison ignores layout and nothing else", () => {
  expect(tokens("f(\n  a,\n  b\n)")).toBe(tokens("f(a, b)"));
  expect(tokens("{ $0.name\n}, partial.name")).toBe(tokens("{ $0.name }, partial.name"));
  expect(tokens("let x")).not.toBe(tokens("letx"));
  expect(tokens("f(a, b)")).not.toBe(tokens("f(a, c)"));
  expect(tokens("[a, b,]")).not.toBe(tokens("[a, b]"));
});

test("a comment is a line of its own", () => {
  expect(code("a\n  // one\nb")).toBe("a\nb");
  expect(code("a // one\nb")).toBe("a // one\nb");
  expect(tokens(code("a // one\nb"))).not.toBe(tokens("a\nb"));
});

test("the expansion says something the snapshot does not: its comments", () => {
  const comments = MACRO_EXPANSION.split("\n").filter((line) => /^\s*\/\//.test(line));
  expect(comments.length).toBeGreaterThan(0);
  expect(comments.filter((line) => line.length > COMMENT_COLUMNS)).toEqual([]);
  expect(snapshot).not.toContain("//");
});

test("no line of the expansion is longer than the listing is wide", () => {
  const long = MACRO_EXPANSION.split("\n").filter((line) => line.length > EXPANSION_COLUMNS);
  expect(long).toEqual([]);
});

// The formatter the snapshot is printed with breaks these after the member.
test.each(["name", "age"])("the closure naming %s is on one line", (member) => {
  expect(MACRO_EXPANSION).toContain(`Self._streamValue({ $0.${member} }, partial.${member})`);
  expect(MACRO_EXPANSION).toContain(`Self._streamValueOrInitial({ $0.${member} }, partial.${member})`);
});

test("the excerpt is a run of lines from the expansion's code", () => {
  const excerpt = partialExcerpt(code(MACRO_EXPANSION));
  const indented = excerpt.replace(/^(?=.)/gm, "  ");
  expect(code(MACRO_EXPANSION)).toContain(indented);
  expect(tokens(snapshot)).toContain(tokens(excerpt));
  expect(excerpt).toMatch(/^struct Partial:/);
  expect(excerpt).toContain("var name: String.Partial?");
  expect(excerpt).not.toContain("//");
});

test("the excerpt fails when the lines it is cut at are gone", () => {
  expect(() => partialExcerpt("struct Person {}")).toThrow();
});

test.each(Object.entries(snippets))("%s is in the README", (_, snippet) => {
  expect(read("README.md")).toContain(snippet);
});
