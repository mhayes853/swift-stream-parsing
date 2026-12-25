import { readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { DEFAULT_LOOK, LOOKS, chooseLook, chooseScheme, lookOf, parseLook, schemeKey } from "./look";

const src = join(import.meta.dirname, "..");
const read = (...path: string[]) => readFileSync(join(src, ...path), "utf8");
const ids = LOOKS.map((look) => look.id);
const [first, second] = ids;

describe("parseLook", () => {
  it("accepts the looks there are and nothing else", () => {
    for (const id of ids) expect(parseLook(id)).toBe(id);
    for (const other of ["", "Tape", "paper", null, undefined]) expect(parseLook(other)).toBeNull();
  });
});

describe("chooseLook", () => {
  it("takes the look a link names over the one remembered, and the default last", () => {
    expect(chooseLook(`?look=${second}`, first)).toBe(second);
    expect(chooseLook("?theme=dark", second)).toBe(second);
    expect(chooseLook("", null)).toBe(DEFAULT_LOOK);
  });

  it("ignores a look that does not exist", () => {
    expect(chooseLook("?look=paper", second)).toBe(second);
    expect(chooseLook("?look=paper", "paper")).toBe(DEFAULT_LOOK);
  });
});

describe("chooseScheme", () => {
  it("takes the scheme a link names, then the one chosen for that look, then the look's own", () => {
    for (const look of LOOKS) {
      const other = look.scheme === "dark" ? "light" : "dark";
      expect(chooseScheme("", null, look.id)).toBe(look.scheme);
      expect(chooseScheme("", other, look.id)).toBe(other);
      expect(chooseScheme(`?theme=${look.scheme}`, other, look.id)).toBe(look.scheme);
      expect(chooseScheme("?theme=sepia", "sepia", look.id)).toBe(look.scheme);
    }
  });

  it("remembers a scheme under the look it was chosen for", () => {
    expect(new Set(ids.map(schemeKey)).size).toBe(ids.length);
  });
});

// The script in index.html runs before any module loads, so it carries its own copy of the list.
describe("index.html", () => {
  const html = read("..", "index.html");

  it("lists the same looks, in the same order, each with the scheme it is designed in", () => {
    const table = /var looks = (\{[^}]*\});/.exec(html);
    expect(table).not.toBeNull();
    expect(Object.entries(JSON.parse(table![1]))).toEqual(LOOKS.map((look) => [look.id, look.scheme]));
    expect(html).toContain(`"theme:" + look`);
    expect(schemeKey(first)).toBe(`theme:${first}`);
  });

  it("is drawn in the default look before the script runs", () => {
    expect(html).toContain(`data-look="${DEFAULT_LOOK}"`);
    expect(html).toContain(`data-theme="${lookOf(DEFAULT_LOOK).scheme}"`);
    expect(DEFAULT_LOOK).toBe(first);
  });
});

/** The custom properties a rule sets, by name. */
function properties(css: string, selector: string): string[] {
  const start = css.indexOf(`${selector} {`);
  if (start < 0) throw new Error(`no rule ${selector}`);
  const body = css.slice(css.indexOf("{", start) + 1, css.indexOf("\n}", start));
  return [...body.matchAll(/^\s*(--[a-z0-9-]+|color-scheme)\s*:/gm)].map((match) => match[1]).sort();
}

/** Every file under `directory` whose name matches, as [path from src, text]. */
function files(directory: string, pattern: RegExp): [string, string][] {
  return readdirSync(join(src, directory), { recursive: true, encoding: "utf8" })
    .filter((file) => pattern.test(file))
    .map((file) => [join(directory, file), read(directory, file)]);
}

const reads = (text: string) => [...text.matchAll(/var\((--[a-z0-9-]+)/g)].map((match) => match[1]);
/** The variables a stylesheet or a component sets for itself: `--x: …` in CSS, `"--x"` inline. */
const sets = (path: string, text: string) =>
  [...text.matchAll(path.endsWith(".css") ? /(--[a-z0-9-]+)\s*:/g : /"(--[a-z0-9-]+)"/g)].map((match) => match[1]);

/** A stylesheet's top-level statements, as the text before each one's opening brace. */
function statements(css: string): string[] {
  const heads: string[] = [];
  let depth = 0;
  let head = "";
  for (const char of css.replace(/\/\*[\s\S]*?\*\//g, "")) {
    if (char === "{") {
      if (depth === 0) heads.push(head.trim());
      depth += 1;
    } else if (char === "}") {
      depth -= 1;
      head = "";
    } else if (depth === 0) {
      head += char;
    }
  }
  return heads;
}

describe("the looks", () => {
  const looks = ids.map((id) => {
    const tokens = read("looks", id, "tokens.css");
    return {
      id,
      tokens,
      base: properties(tokens, `:root[data-look="${id}"]`),
      light: properties(tokens, `:root[data-look="${id}"][data-theme="light"]`),
      own: files(join("looks", id), /\.(css|tsx)$/).filter(([path]) => !path.endsWith("tokens.css"))
    };
  });
  const shared = [...files(".", /\.css$/), ...files(".", /\.tsx$/)].filter(([path]) => !path.startsWith("looks"));
  const local = new Set(shared.flatMap(([path, text]) => sets(path, text)));
  // What the page publishes on the document for stylesheets to move things by (`fx/scroll.ts`).
  for (const name of ["--scroll-y", "--scroll-v"]) local.add(name);
  const vocabulary = [...new Set(shared.flatMap(([, text]) => reads(text)))].filter((name) => !local.has(name)).sort();

  it("are each a directory with its variables, its rules and its parts, and each is loaded", () => {
    expect(readdirSync(join(src, "looks"), { withFileTypes: true }).filter((entry) => entry.isDirectory()).map((entry) => entry.name).sort()).toEqual(
      [...ids].sort()
    );
    const main = read("main.tsx");
    const parts = read("looks", "parts.ts");
    for (const id of ids) {
      expect(main).toContain(`./looks/${id}/tokens.css`);
      expect(parts).toContain(`from "./${id}"`);
      expect(read("looks", id, "index.tsx")).toContain(`"./look.css"`);
    }
  });

  it("each set every variable the shared stylesheets read", () => {
    expect(vocabulary.length).toBeGreaterThan(30);
    for (const look of looks) for (const name of vocabulary) expect(look.base, `${look.id} ${name}`).toContain(name);
  });

  it("restate for light exactly the variables that are colours", () => {
    for (const look of looks) {
      for (const name of look.light) expect(look.base, `${look.id} ${name}`).toContain(name);
      expect(look.light).toContain("--plane");
      expect(look.light).not.toContain("--font-sans");
      expect(look.light).not.toContain("--radius");
    }
  });

  it("read no variable in their own rules that they or the shared sheets do not set", () => {
    for (const look of looks) {
      const mine = new Set([...look.base, ...local, ...look.own.flatMap(([path, text]) => sets(path, text))]);
      for (const [path, text] of look.own) for (const name of reads(text)) expect(mine.has(name), `${path} ${name}`).toBe(true);
    }
  });

  it("keep every rule of their own behind their own attribute", () => {
    for (const look of looks) {
      for (const [path, text] of [["tokens.css", look.tokens], ...look.own.filter(([path]) => path.endsWith(".css"))]) {
        const heads = statements(text);
        expect(heads.length, path).toBeGreaterThan(0);
        for (const head of heads) {
          // Keyframes and registered properties are global names, so they carry the look's.
          if (/^@(keyframes|property)\s/.test(head)) expect(head, path).toMatch(new RegExp(`^@(keyframes|property)\\s+(--)?${look.id}-`));
          else for (const selector of head.split(",")) expect(selector.trim(), path).toMatch(new RegExp(`^:root\\[data-look="${look.id}"\\]`));
        }
      }
    }
  });
});
