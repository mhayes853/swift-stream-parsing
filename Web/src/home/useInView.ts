import { useEffect, useRef, useState } from "react";

/**
 * Whether an element has scrolled into view. `once` latches it, for an entrance that should not
 * replay. Where there is no IntersectionObserver the element counts as in view.
 */
export function useInView<T extends Element>(options: { once?: boolean; margin?: string } = {}) {
  const { once = false, margin = "0px" } = options;
  const ref = useRef<T>(null);
  const [inView, setInView] = useState(() => typeof IntersectionObserver === "undefined");
  useEffect(() => {
    const element = ref.current;
    if (!element || typeof IntersectionObserver === "undefined") return;
    const observer = new IntersectionObserver(
      ([entry]) => {
        if (entry.isIntersecting) {
          setInView(true);
          if (once) observer.disconnect();
        } else if (!once) {
          setInView(false);
        }
      },
      { rootMargin: margin, threshold: 0.12 }
    );
    observer.observe(element);
    return () => observer.disconnect();
  }, [once, margin]);
  return [ref, inView] as const;
}

export const prefersReducedMotion = () =>
  typeof window !== "undefined" && (window.matchMedia?.("(prefers-reduced-motion: reduce)").matches ?? false);
