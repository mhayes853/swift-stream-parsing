export type Theme = "dark" | "light";

export const DEFAULT_THEME: Theme = "dark";

/** The script in index.html reads it too. */
export const THEME_KEY = "theme";

export function parseTheme(value: string | null | undefined): Theme | null {
  return value === "dark" || value === "light" ? value : null;
}
