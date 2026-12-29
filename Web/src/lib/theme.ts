export type Theme = "dark" | "light";

export const DEFAULT_THEME: Theme = "dark";

// Duplicated in index.html's pre-paint script; verified by theme.test.ts.
export const THEME_KEY = "theme";

export function parseTheme(value: string | null | undefined): Theme | null {
  return value === "dark" || value === "light" ? value : null;
}
