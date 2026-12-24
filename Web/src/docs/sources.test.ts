import { readFileSync } from "node:fs";
import { expect, test } from "vitest";
import { MACRO_EXPANSION, MACRO_INPUT, partialExcerpt } from "./expansion";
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

test("the expansion is the Basic snapshot", () => {
  expect(MACRO_EXPANSION).toBe(literalAfter(basic, "expansion: {"));
});

test("the excerpt is a run of lines from the expansion", () => {
  const excerpt = partialExcerpt(MACRO_EXPANSION);
  const indented = excerpt.replace(/^(?=.)/gm, "  ");
  expect(MACRO_EXPANSION).toContain(indented);
  expect(excerpt).toMatch(/^struct Partial:/);
  expect(excerpt).toContain("var name: String.Partial?");
});

test("the excerpt fails when the lines it is cut at are gone", () => {
  expect(() => partialExcerpt("struct Person {}")).toThrow();
});

test.each(Object.entries(snippets))("%s is in the README", (_, snippet) => {
  expect(read("README.md")).toContain(snippet);
});
