import { useCallback, useEffect, useLayoutEffect, useRef, useState } from "react";
import { DEFAULT_LOOK, type LookId, parseLook } from "../lib/look";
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

export function useTheme() {
  const [theme, setTheme] = useState(() => document.documentElement.dataset.theme ?? "dark");
  useEffect(() => {
    document.documentElement.dataset.theme = theme;
  }, [theme]);
  const toggle = useCallback(
    () =>
      setTheme((t) => {
        const next = t === "dark" ? "light" : "dark";
        // Read back by the script in index.html, so the choice survives a reload.
        try {
          localStorage.setItem("theme", next);
        } catch {
          // Storage can be unavailable; the toggle still works for this visit.
        }
        return next;
      }),
    []
  );
  return [theme, toggle] as const;
}

/** The look the document is drawn in. The script in index.html has already set it by the time
 *  this runs; choosing another is remembered the same way the colour scheme is. */
export function useLook() {
  const [look, setLook] = useState<LookId>(() => parseLook(document.documentElement.dataset.look) ?? DEFAULT_LOOK);
  useEffect(() => {
    document.documentElement.dataset.look = look;
  }, [look]);
  const choose = useCallback((value: string) => {
    const next = parseLook(value);
    if (next === null) return;
    try {
      localStorage.setItem("look", next);
    } catch {
      // Storage can be unavailable; the choice still holds for this visit.
    }
    setLook(next);
  }, []);
  return [look, choose] as const;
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
