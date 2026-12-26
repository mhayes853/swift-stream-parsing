export type Theme = "dark" | "light";

/** The colour scheme the site is designed in, and what it opens in until the reader chooses. */
export const DEFAULT_THEME: Theme = "dark";

/** Where the reader's choice is remembered. The script in index.html reads it too. */
export const THEME_KEY = "theme";

export function parseTheme(value: string | null | undefined): Theme | null {
  return value === "dark" || value === "light" ? value : null;
}
