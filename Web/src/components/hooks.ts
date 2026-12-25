import { useCallback, useEffect, useLayoutEffect, useRef, useState } from "react";
import { DEFAULT_LOOK, type Scheme, chooseScheme, lookOf, parseLook, parseScheme, schemeKey } from "../lib/look";
import { parseRoute, type Route } from "../lib/route";

export function useInnerWidth<T extends HTMLElement>(initial: number) {
  const ref = useRef<T>(null);
  const [width, setWidth] = useState(initial);
  useLayoutEffect(() => {
    const el = ref.current;
    if (!el) return;
    const measure = () => {
      const style = getComputedStyle(el);
      const inner = el.clientWidth - parseFloat(style.paddingLeft) - parseFloat(style.paddingRight);
      if (inner > 0) setWidth(inner);
    };
    measure();
    const observer = new ResizeObserver(measure);
    observer.observe(el);
    return () => observer.disconnect();
  }, []);
  return [ref, width] as const;
}

export function useMediaQuery(query: string): boolean {
  const [matches, setMatches] = useState(() => window.matchMedia(query).matches);
  useEffect(() => {
    const media = window.matchMedia(query);
    const update = () => setMatches(media.matches);
    update();
    media.addEventListener("change", update);
    return () => media.removeEventListener("change", update);
  }, [query]);
  return matches;
}

export function useEscape(action: () => void) {
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") action();
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [action]);
}

/** The look the document is drawn in and its colour scheme. The script in index.html has set
 *  both by the time this runs. Each look remembers its own scheme, so choosing a look also puts
 *  the page in the scheme that look was last seen in, or the one it is designed in. */
export function useAppearance() {
  const [appearance, setAppearance] = useState(() => {
    const look = parseLook(document.documentElement.dataset.look) ?? DEFAULT_LOOK;
    return { look, theme: parseScheme(document.documentElement.dataset.theme) ?? lookOf(look).scheme };
  });
  // A newly mounted canvas reads its palette in a passive effect. Reduced motion
  // paints immediately there, before a MutationObserver can report a later change.
  useLayoutEffect(() => {
    document.documentElement.dataset.look = appearance.look;
    document.documentElement.dataset.theme = appearance.theme;
  }, [appearance]);
  const chooseLook = useCallback((value: string) => {
    const look = parseLook(value);
    if (look === null) return;
    remember("look", look);
    setAppearance({ look, theme: chooseScheme("", recall(schemeKey(look)), look) });
  }, []);
  const toggleTheme = useCallback(
    () =>
      setAppearance(({ look, theme }) => {
        const next: Scheme = theme === "dark" ? "light" : "dark";
        remember(schemeKey(look), next);
        return { look, theme: next };
      }),
    []
  );
  return { ...appearance, chooseLook, toggleTheme };
}

// Storage can be unavailable; the choice then holds for this visit only.
function remember(key: string, value: string) {
  try {
    localStorage.setItem(key, value);
  } catch {
    // Nothing to do.
  }
}
function recall(key: string): string | null {
  try {
    return localStorage.getItem(key);
  } catch {
    return null;
  }
}

export function useRoute(): Route {
  const [route, setRoute] = useState(() => parseRoute(window.location.hash));
  useEffect(() => {
    const sync = () => setRoute(parseRoute(window.location.hash));
    window.addEventListener("hashchange", sync);
    return () => window.removeEventListener("hashchange", sync);
  }, []);
  return route;
}
