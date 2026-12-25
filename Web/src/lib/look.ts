// A look is one way of drawing the site: a set of style variables (`src/looks/<id>/tokens.css`),
// rules of its own (`look.css`) and the parts only it has (`index.tsx`): how the hero's demo is
// drawn and what runs behind the page. The `data-look` attribute on the document chooses one.
// The list is in the order the picker shows it; the first is the default.

export type Scheme = "dark" | "light";

/** How a heading's text comes onto the page: all at once, a character at a time, or resolving
 *  out of the bytes that spell it. */
export type Arrival = "plain" | "type" | "decode";
// `rate`: characters a second, unless the reader has set a rate of their own (`fx/stream.ts`).
// `lens`: whether the letters under the pointer show the byte that encodes them.

export const LOOKS = [
  { id: "flow", name: "Flow", scheme: "dark", arrival: "decode", rate: 48, lens: false },
  { id: "tape", name: "Tape", scheme: "light", arrival: "plain", rate: 120, lens: false },
  { id: "wire", name: "Wire", scheme: "dark", arrival: "type", rate: 120, lens: true },
] as const satisfies readonly { id: string; name: string; scheme: Scheme; arrival: Arrival; rate: number; lens: boolean }[];

export type LookId = (typeof LOOKS)[number]["id"];

export const DEFAULT_LOOK: LookId = LOOKS[0].id;

/** The look a string names, if it names one. */
export function parseLook(value: string | null | undefined): LookId | null {
  return LOOKS.find((look) => look.id === value)?.id ?? null;
}

export function lookOf(id: LookId) {
  return LOOKS.find((look) => look.id === id)!;
}

/** The look to open in: the one a link names, else the one chosen last time, else the default. */
export function chooseLook(search: string, stored: string | null): LookId {
  return parseLook(new URLSearchParams(search).get("look")) ?? parseLook(stored) ?? DEFAULT_LOOK;
}

export function parseScheme(value: string | null | undefined): Scheme | null {
  return value === "dark" || value === "light" ? value : null;
}

/** Where a look's colour scheme is remembered. Each look keeps its own: a look is designed in
 *  one scheme first, and choosing the other for one says nothing about the rest. */
export const schemeKey = (look: LookId) => `theme:${look}`;

/** The colour scheme to open a look in: the one a link names, else the one chosen for this look
 *  last time, else the one the look is designed in. */
export function chooseScheme(search: string, stored: string | null, look: LookId): Scheme {
  return parseScheme(new URLSearchParams(search).get("theme")) ?? parseScheme(stored) ?? lookOf(look).scheme;
}
