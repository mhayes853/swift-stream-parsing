import { expect, it } from "vitest";

// macOS and Windows ignore case in a file name, so there `./River` finds `river.ts` before
// `River.tsx`. Linux does not, and builds either way.
it("has no two modules whose import paths differ only in case", () => {
  const modules = Object.keys(import.meta.glob("./**/*.{ts,tsx}")).map((path) => path.replace(/\.tsx?$/, ""));
  expect(modules).toContain("./App");
  const seen = new Map<string, string>();
  const clashes = modules.flatMap((path) => {
    const other = seen.get(path.toLowerCase());
    seen.set(path.toLowerCase(), path);
    return other ? [[other, path]] : [];
  });
  expect(clashes).toEqual([]);
});
