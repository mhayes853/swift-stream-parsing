import { readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { DEFAULT_THEME, THEME_KEY, parseTheme } from "./theme";

const src = join(import.meta.dirname, "..");
const read = (...path: string[]) => readFileSync(join(src, ...path), "utf8");

describe("parseTheme", () => {
  it("accepts the two schemes and nothing else", () => {
    expect(parseTheme("dark")).toBe("dark");
    expect(parseTheme("light")).toBe("light");
    for (const other of ["", "Dark", "sepia", null, undefined]) expect(parseTheme(other)).toBeNull();
  });
});

// The script in index.html runs before any module loads, so it repeats the key and the default.
describe("index.html", () => {
  const html = read("..", "index.html");

  it("opens in the default scheme and reads the choice where the toggle writes it", () => {
    expect(html).toContain(`data-theme="${DEFAULT_THEME}"`);
    expect(html).toContain(`localStorage.getItem("${THEME_KEY}")`);
  });
});

/** The custom properties a rule sets, by name. */
function properties(css: string, selector: string): string[] {
  const start = css.indexOf(`${selector} {`);
  if (start < 0) throw new Error(`no rule ${selector}`);
  const body = css.slice(css.indexOf("{", start) + 1, css.indexOf("\n}", start));
  return [...body.matchAll(/^\s*(--[a-z0-9-]+|color-scheme)\s*:/gm)].map((match) => match[1]).sort();
}

/** Every file whose name matches, as [path from src, text]. */
function files(pattern: RegExp): [string, string][] {
  return readdirSync(src, { recursive: true, encoding: "utf8" })
    .filter((file) => pattern.test(file))
    .map((file) => [file, read(file)]);
}

const reads = (text: string) => [...text.matchAll(/var\((--[a-z0-9-]+)/g)].map((match) => match[1]);
/** The variables a stylesheet or a component sets for itself: `--x: …` in CSS, `"--x"` inline. */
const sets = (path: string, text: string) =>
  [...text.matchAll(path.endsWith(".css") ? /(--[a-z0-9-]+)\s*:/g : /"(--[a-z0-9-]+)"/g)].map((match) => match[1]);

describe("the variables", () => {
  const path = join("flow", "tokens.css");
  const tokens = read(path);
  const base = properties(tokens, ":root");
  const light = properties(tokens, `:root[data-theme="light"]`);
  const all = files(/\.(css|tsx)$/).filter(([file]) => !file.endsWith(".test.tsx"));
  const rest = all.filter(([file]) => file !== path);

  it("are each set before anything reads them", () => {
    const set = new Set([...base, ...rest.flatMap(([file, text]) => sets(file, text))]);
    for (const [file, text] of all) for (const name of reads(text)) expect(set.has(name), `${file} ${name}`).toBe(true);
  });

  it("are each read by something", () => {
    // The river's canvas takes its colours by name.
    const used = new Set(all.flatMap(([, text]) => [...reads(text), ...[...text.matchAll(/read\("(--[a-z0-9-]+)"\)/g)].map((match) => match[1])]));
    expect(base.filter((name) => name !== "color-scheme" && !used.has(name))).toEqual([]);
  });

  it("are restated for light only where they are colours", () => {
    for (const name of light) expect(base).toContain(name);
    expect(light).toContain("--plane");
    expect(light).not.toContain("--font-sans");
    expect(light).not.toContain("--radius");
  });
});
