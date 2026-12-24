import { useEffect } from "react";
import { useAppearance, useRoute } from "./components/hooks";
import { DocsPage } from "./docs/DocsPage";
import { API_REFERENCE_URL } from "./docs/links";
import { LookContext } from "./fx/look";
import { useScrollVariables } from "./fx/scroll";
import { LOOKS } from "./lib/look";
import { formatRoute } from "./lib/route";
import { PARTS } from "./looks/parts";
import { Home } from "./pages/Home";

const REPOSITORY_URL = "https://github.com/mhayes853/swift-stream-parsing";
const HOME = formatRoute({ page: "home" });
const DOCS = formatRoute({ page: "docs", section: null });

export function App() {
  const route = useRoute();
  const { look, theme, chooseLook, toggleTheme } = useAppearance();
  const { Ambient } = PARTS[look];
  useScrollVariables();
  const { page } = route;
  const section = route.page === "docs" ? route.section : null;

  useEffect(() => {
    // A section is the guide's to scroll to.
    if (section === null) window.scrollTo({ top: 0, behavior: "instant" });
  }, [page, section]);

  return (
    <LookContext.Provider value={look}>
      {Ambient && <Ambient />}
      <header className="topbar">
        <a className="brand" href={HOME}>
          <span className="brand-mark" aria-hidden="true">
            <i />
            <i />
            <i />
          </span>
          swift-stream-parsing
        </a>
        <nav className="site-nav" aria-label="Site">
          <a href={HOME} aria-current={page === "home" ? "page" : undefined}>
            Walkthrough
          </a>
          <a href={DOCS} aria-current={page === "docs" ? "page" : undefined}>
            Docs
          </a>
          <a href={API_REFERENCE_URL}>API reference</a>
          <a href={REPOSITORY_URL}>GitHub</a>
        </nav>
        <label className="look-picker">
          <span>Look</span>
          <select value={look} onChange={(event) => chooseLook(event.target.value)} aria-label="Look">
            {LOOKS.map(({ id, name }) => (
              <option key={id} value={id}>
                {name}
              </option>
            ))}
          </select>
        </label>
        <button className="theme-toggle" onClick={toggleTheme} aria-label="Toggle colour scheme">
          {theme === "dark" ? "☾" : "☀"}
        </button>
      </header>

      <main className="page">{route.page === "home" ? <Home /> : <DocsPage section={route.section} />}</main>

      <footer className="footer">
        <span>swift-stream-parsing · MIT licence</span>
        <nav aria-label="Footer">
          <a href={DOCS}>Docs</a>
          <a href={API_REFERENCE_URL}>API reference</a>
          <a href={REPOSITORY_URL}>GitHub</a>
        </nav>
      </footer>
    </LookContext.Provider>
  );
}
