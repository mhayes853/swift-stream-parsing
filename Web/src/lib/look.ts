// A look is one set of style variables (`src/looks/<id>.css`), chosen by the `data-look`
// attribute on the document. The list is in the order the picker shows it; the first is the
// default.

export const LOOKS = [
  { id: "paper", name: "Paper" },
  { id: "blueprint", name: "Blueprint" },
  { id: "clean", name: "Clean" },
  { id: "terminal", name: "Terminal" },
  { id: "night", name: "Night" }
] as const;

export type LookId = (typeof LOOKS)[number]["id"];

export const DEFAULT_LOOK: LookId = LOOKS[0].id;

/** The look a string names, if it names one. */
export function parseLook(value: string | null | undefined): LookId | null {
  return LOOKS.find((look) => look.id === value)?.id ?? null;
}

/** The look to open in: the one a link names, else the one chosen last time, else the default. */
export function chooseLook(search: string, stored: string | null): LookId {
  return parseLook(new URLSearchParams(search).get("look")) ?? parseLook(stored) ?? DEFAULT_LOOK;
}
