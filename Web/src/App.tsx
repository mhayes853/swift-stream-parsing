import { Suspense, lazy, useEffect } from "react";
import { useRoute, useTheme } from "./components/hooks";
import { Backdrop } from "./flow/Backdrop";
import { formatRoute } from "./lib/route";
import { Home } from "./pages/Home";

const REPOSITORY_URL = "https://github.com/mhayes853/swift-stream-parsing";
const HOME = formatRoute({ page: "home" });
// Nothing on the site links to the guide for now. It still opens at `#/docs`, and is only
// downloaded there.
const DocsPage = lazy(() => import("./docs/DocsPage").then((module) => ({ default: module.DocsPage })));

export function App() {
  const route = useRoute();
  const { theme, toggleTheme } = useTheme();
  const { page } = route;
  const section = route.page === "docs" ? route.section : null;

  useEffect(() => {
    // A section is the guide's to scroll to.
    if (section === null) window.scrollTo({ top: 0, behavior: "instant" });
  }, [page, section]);

  return (
    <>
      <Backdrop />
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
          <a href={REPOSITORY_URL}>GitHub</a>
        </nav>
        <button className="theme-toggle" onClick={toggleTheme} aria-label="Toggle colour scheme">
          {theme === "dark" ? "☾" : "☀"}
        </button>
      </header>

      <main className="page">
        {route.page === "home" ? (
          <Home />
        ) : (
          <Suspense>
            <DocsPage section={route.section} />
          </Suspense>
        )}
      </main>

      <footer className="footer">
        <span>swift-stream-parsing · MIT licence</span>
        <nav aria-label="Footer">
          <a href={REPOSITORY_URL}>GitHub</a>
        </nav>
      </footer>
    </>
  );
}
