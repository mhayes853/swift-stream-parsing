import { describe, expect, it } from "vitest";
import { formatRoute, parseRoute, type Route } from "./route";

describe("parseRoute", () => {
  it("reads the guide and its section out of the hash", () => {
    expect(parseRoute("#/docs")).toEqual({ page: "docs", section: null });
    expect(parseRoute("#/docs/")).toEqual({ page: "docs", section: null });
    expect(parseRoute("#/docs/getting-started")).toEqual({ page: "docs", section: "getting-started" });
  });

  it("decodes everything after the prefix as the section", () => {
    expect(parseRoute("#/docs/a%20b")).toEqual({ page: "docs", section: "a b" });
    expect(parseRoute("#/docs/a/b")).toEqual({ page: "docs", section: "a/b" });
  });

  it.each(["", "#", "#/", "#/nowhere", "#/docsify", "#/flow/dispatcher", "#/docs/%E0%A4%A"])(
    "treats %j as home",
    (hash) => {
      expect(parseRoute(hash)).toEqual({ page: "home" });
    }
  );
});

describe("formatRoute", () => {
  it.each<[Route, string]>([
    [{ page: "home" }, "#/"],
    [{ page: "docs", section: null }, "#/docs"],
    [{ page: "docs", section: "getting-started" }, "#/docs/getting-started"],
    [{ page: "docs", section: "a b/c?" }, "#/docs/a%20b%2Fc%3F"]
  ])("%j is %s, and parses back to itself", (route, hash) => {
    expect(formatRoute(route)).toBe(hash);
    expect(parseRoute(hash)).toEqual(route);
  });
});
