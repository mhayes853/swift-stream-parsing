import { type CSSProperties, type PointerEvent, type ReactNode, useEffect, useLayoutEffect, useRef, useState } from "react";
import { useSectionInView } from "../components/hooks";
import { onScrollSignal } from "../fx/scroll";
import { cx } from "../lib/cx";
import { formatRoute } from "../lib/route";
import type { Theme } from "../lib/theme";
import { type Edges, FOLD_AT, lensMove } from "./lens";
import "./topbar.css";

const HOME = formatRoute({ page: "home" });

export const SECTIONS = [
  { id: "walkthrough", name: "Walkthrough" },
  { id: "throughput", name: "Throughput" }
] as const;
export type SectionId = (typeof SECTIONS)[number]["id"];
const IDS = SECTIONS.map(({ id }) => id);

/** Two pieces of glass over the page: the name on the left, the links on the right. Once the page
 *  is scrolled the name folds into the mark. */
export function TopBar({
  page,
  repository,
  theme,
  onSection,
  onToggleTheme
}: {
  page: "home" | "docs";
  repository: string;
  theme: Theme;
  onSection: (id: SectionId) => void;
  onToggleTheme: () => void;
}) {
  const current = useSectionInView(IDS, page === "home");
  const [folded, setFolded] = useState(false);
  useEffect(() => onScrollSignal(({ y }) => setFolded(y > FOLD_AT)), []);

  return (
    <header className={cx("topbar", folded && "folded")}>
      <Glass className="brand-glass">
        <a className="brand" href={HOME} aria-label="swift-stream-parsing">
          <span className="brand-mark" aria-hidden="true">
            <i />
            <i />
            <i />
          </span>
          <span className="brand-name" aria-hidden="true">
            <span>swift-stream-parsing</span>
          </span>
        </a>
      </Glass>
      <Glass className="nav-glass">
        <nav className="site-nav" aria-label="Site">
          <Sections current={current} onSection={onSection} />
          <a className="repository" href={repository}>
            <GitHubMark />
            <span className="repository-name">GitHub</span>
            <Star />
          </a>
        </nav>
        <button className="theme-toggle" onClick={onToggleTheme} aria-label="Toggle colour scheme" aria-pressed={theme === "light"}>
          <svg viewBox="0 0 20 20" aria-hidden="true">
            <circle cx="10" cy="10" r="7.6" fill="none" stroke="currentColor" strokeWidth="1.7" />
            <path d="M10 2.4a7.6 7.6 0 0 1 0 15.2z" fill="currentColor" />
          </svg>
        </button>
      </Glass>
    </header>
  );
}

/** A pane whose shine follows the pointer. */
function Glass({ className, children }: { className: string; children: ReactNode }) {
  const shine = (event: PointerEvent<HTMLDivElement>) => {
    const box = event.currentTarget.getBoundingClientRect();
    event.currentTarget.style.setProperty("--shine-x", `${event.clientX - box.left}px`);
    event.currentTarget.style.setProperty("--shine-y", `${event.clientY - box.top}px`);
  };
  return (
    <div className={cx("glass", className)} onPointerMove={shine}>
      {children}
    </div>
  );
}

/** The sections of the page, with a lens over the one being read. */
function Sections({ current, onSection }: { current: SectionId | null; onSection: (id: SectionId) => void }) {
  const ref = useRef<HTMLDivElement>(null);
  const index = SECTIONS.findIndex(({ id }) => id === current);
  // Off every section the lens fades where it was, so it keeps the last place it had.
  const [at, setAt] = useState(Math.max(index, 0));
  const [forward, setForward] = useState(true);
  if (index >= 0 && index !== at) {
    setAt(index);
    setForward(index > at);
  }

  const [edges, setEdges] = useState<Edges | null>(null);
  useLayoutEffect(() => {
    const list = ref.current;
    const link = list?.querySelectorAll<HTMLElement>("button")[at];
    if (!list || !link) return;
    const measure = () =>
      setEdges({ left: link.offsetLeft, right: list.clientWidth - link.offsetLeft - link.offsetWidth });
    measure();
    const observer = new ResizeObserver(measure);
    observer.observe(list);
    observer.observe(link);
    return () => observer.disconnect();
  }, [at]);

  const move = lensMove(forward);
  const style = { ...edges, "--lens-left": `${move.left}ms`, "--lens-right": `${move.right}ms` } as CSSProperties;
  return (
    <div ref={ref} className="site-sections">
      <span className={cx("lens", index >= 0 && "shown")} aria-hidden="true" style={style} />
      {SECTIONS.map(({ id, name }) => (
        <button key={id} aria-current={id === current ? "location" : undefined} onClick={() => onSection(id)}>
          {name}
        </button>
      ))}
    </div>
  );
}

const GitHubMark = () => (
  <svg viewBox="0 0 16 16" aria-hidden="true">
    <path
      fill="currentColor"
      d="M8 0C3.58 0 0 3.58 0 8c0 3.54 2.29 6.53 5.47 7.59.4.07.55-.17.55-.38 0-.19-.01-.82-.01-1.49-2.01.37-2.53-.49-2.69-.94-.09-.23-.48-.94-.82-1.13-.28-.15-.68-.52-.01-.53.63-.01 1.08.58 1.23.82.72 1.21 1.87.87 2.33.66.07-.52.28-.87.51-1.07-1.78-.2-3.64-.89-3.64-3.95 0-.87.31-1.59.82-2.15-.08-.2-.36-1.02.08-2.12 0 0 .67-.21 2.2.82.64-.18 1.32-.27 2-.27s1.36.09 2 .27c1.53-1.04 2.2-.82 2.2-.82.44 1.1.16 1.92.08 2.12.51.56.82 1.27.82 2.15 0 3.07-1.87 3.75-3.65 3.95.29.25.54.73.54 1.48 0 1.07-.01 1.93-.01 2.2 0 .21.15.46.55.38A8.01 8.01 0 0 0 16 8c0-4.42-3.58-8-8-8"
    />
  </svg>
);

const Star = () => (
  <svg className="star" viewBox="0 0 20 20" aria-hidden="true">
    <path d="M10 1.9l2.5 5.1 5.6.8-4.05 3.95.95 5.6L10 14.7l-5 2.65.95-5.6L1.9 7.8 7.5 7z" />
  </svg>
);
