import { readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { DEFAULT_LOOK, LOOKS, chooseLook, parseLook } from "./look";

const src = join(import.meta.dirname, "..");
const read = (...path: string[]) => readFileSync(join(src, ...path), "utf8");
const ids = LOOKS.map((look) => look.id);

describe("parseLook", () => {
  it("accepts the looks there are and nothing else", () => {
    for (const id of ids) expect(parseLook(id)).toBe(id);
    for (const other of ["", "Paper", "neon", null, undefined]) expect(parseLook(other)).toBeNull();
  });
});

describe("chooseLook", () => {
  it("takes the look a link names over the one remembered, and the default last", () => {
    expect(chooseLook("?look=terminal", "clean")).toBe("terminal");
    expect(chooseLook("?theme=dark", "clean")).toBe("clean");
    expect(chooseLook("", null)).toBe(DEFAULT_LOOK);
  });

  it("ignores a look that does not exist", () => {
    expect(chooseLook("?look=neon", "clean")).toBe("clean");
    expect(chooseLook("?look=neon", "neon")).toBe(DEFAULT_LOOK);
  });
});

// The script in index.html runs before any module loads, so it carries its own copy of the list.
describe("index.html", () => {
  const html = read("..", "index.html");

  it("lists the same looks, in the same order", () => {
    const list = /var looks = (\[[^\]]*\]);/.exec(html);
    expect(list).not.toBeNull();
    expect(JSON.parse(list![1])).toEqual(ids);
  });

  it("is drawn in the default look before the script runs", () => {
    expect(html).toContain(`data-look="${DEFAULT_LOOK}"`);
    expect(DEFAULT_LOOK).toBe(ids[0]);
  });
});

/** The custom properties a rule sets, by name. */
function properties(css: string, selector: string): string[] {
  const start = css.indexOf(`${selector} {`);
  if (start < 0) throw new Error(`no rule ${selector}`);
  const body = css.slice(css.indexOf("{", start) + 1, css.indexOf("\n}", start));
  return [...body.matchAll(/^\s*(--[a-z0-9-]+|color-scheme)\s*:/gm)].map((match) => match[1]).sort();
}

/** Every stylesheet and component under `directory`, as [path, text]. */
function files(directory: string, pattern: RegExp): [string, string][] {
  return readdirSync(join(src, directory), { recursive: true, encoding: "utf8" })
    .filter((file) => pattern.test(file))
    .map((file) => [join(directory, file), read(directory, file)]);
}

describe("the looks", () => {
  const looks = ids.map((id) => {
    const css = read("looks", `${id}.css`);
    return {
      id,
      css,
      base: properties(css, `:root[data-look="${id}"]`),
      light: properties(css, `:root[data-look="${id}"][data-theme="light"]`)
    };
  });

  it("are each loaded", () => {
    const main = read("main.tsx");
    for (const id of ids) expect(main).toContain(`./looks/${id}.css`);
    expect(readdirSync(join(src, "looks")).sort()).toEqual(ids.map((id) => `${id}.css`).sort());
  });

  it("all set the same variables, so switching leaves none behind from the last look", () => {
    for (const look of looks) {
      expect(look.base, look.id).toEqual(looks[0].base);
      expect(look.light, look.id).toEqual(looks[0].light);
    }
  });

  it("restate for light exactly the variables that are colours", () => {
    for (const look of looks) {
      for (const name of look.light) expect(look.base, `${look.id} ${name}`).toContain(name);
    }
    expect(looks[0].light).toContain("--plane");
    expect(looks[0].light).not.toContain("--font-sans");
    expect(looks[0].light).not.toContain("--radius");
  });

  it("define every variable the components read", () => {
    const sheets = files(".", /\.css$/);
    const used = new Set(sheets.flatMap(([, text]) => [...text.matchAll(/var\((--[a-z0-9-]+)/g)].map((match) => match[1])));
    // A variable a component sets for itself, in its stylesheet or inline, is not a look's to set.
    const own = new Set([
      ...sheets
        .filter(([path]) => !path.startsWith("looks"))
        .flatMap(([, text]) => [...text.matchAll(/(--[a-z0-9-]+)\s*:/g)].map((match) => match[1])),
      ...files(".", /\.tsx$/).flatMap(([, text]) => [...text.matchAll(/"(--[a-z0-9-]+)"/g)].map((match) => match[1]))
    ]);
    const needed = [...used].filter((name) => !own.has(name)).sort();
    expect(needed.length).toBeGreaterThan(30);
    for (const name of needed) expect(looks[0].base, name).toContain(name);
  });

  it("keep every rule of their own behind their own attribute", () => {
    for (const look of looks) {
      const selectors = [...look.css.replace(/\/\*[\s\S]*?\*\//g, "").matchAll(/(^|\})\s*([^{}@]+)\{/g)].flatMap((match) =>
        match[2].split(",").map((selector) => selector.trim())
      );
      expect(selectors.length).toBeGreaterThan(1);
      for (const selector of selectors) expect(selector, look.id).toMatch(new RegExp(`^:root\\[data-look="${look.id}"\\]`));
    }
  });
});
