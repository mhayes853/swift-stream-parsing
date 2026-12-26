import { useCallback, useEffect, useLayoutEffect, useRef, useState } from "react";
import { DEFAULT_THEME, THEME_KEY, type Theme, parseTheme } from "../lib/theme";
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

/** The document's colour scheme. The script in index.html has set it by the time this runs. */
export function useTheme() {
  const [theme, setTheme] = useState(() => parseTheme(document.documentElement.dataset.theme) ?? DEFAULT_THEME);
  useLayoutEffect(() => {
    document.documentElement.dataset.theme = theme;
  }, [theme]);
  const toggleTheme = useCallback(() => {
    const next: Theme = theme === "dark" ? "light" : "dark";
    try {
      localStorage.setItem(THEME_KEY, next);
    } catch {
      // Storage can be unavailable; the choice then holds for this visit only.
    }
    setTheme(next);
  }, [theme]);
  return { theme, toggleTheme };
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

/** The one of these sections being read, which is the one crossing a line two fifths of the way
 *  down the screen, or null. Nothing is looked for while `active` is false. */
export function useSectionInView<Id extends string>(ids: readonly Id[], active: boolean): Id | null {
  const [current, setCurrent] = useState<Id | null>(null);
  useEffect(() => {
    if (!active || typeof IntersectionObserver === "undefined") return;
    const crossing = new Set<string>();
    const observer = new IntersectionObserver(
      (entries) => {
        for (const { target, isIntersecting } of entries) {
          if (isIntersecting) crossing.add(target.id);
          else crossing.delete(target.id);
        }
        setCurrent(ids.find((id) => crossing.has(id)) ?? null);
      },
      { rootMargin: "-40% 0px -60% 0px" }
    );
    for (const id of ids) {
      const section = document.getElementById(id);
      if (section) observer.observe(section);
    }
    return () => {
      observer.disconnect();
      setCurrent(null);
    };
  }, [ids, active]);
  return current;
}
