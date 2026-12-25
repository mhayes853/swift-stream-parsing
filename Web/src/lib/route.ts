export type Route = { page: "home" } | { page: "docs"; section: string | null };

// `#/` is home; `#/docs` and `#/docs/<section>` are the guide. Anything unrecognised is home.
export function parseRoute(hash: string): Route {
  const match = /^#\/docs(?:\/(.*))?$/.exec(hash);
  if (!match) return { page: "home" };
  try {
    return { page: "docs", section: decodeURIComponent(match[1] ?? "") || null };
  } catch {
    // A malformed percent escape.
    return { page: "home" };
  }
}

export function formatRoute(route: Route): string {
  if (route.page === "home") return "#/";
  return route.section ? `#/docs/${encodeURIComponent(route.section)}` : "#/docs";
}
