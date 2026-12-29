import { Suspense, lazy, useEffect, useRef } from "react";
import { useRoute, useTheme } from "./components/hooks";
import { Backdrop } from "./flow/Backdrop";
import { type SectionId, TopBar } from "./flow/TopBar";
import { scrollToSection } from "./home/Hero";
import { formatRoute } from "./lib/route";
import { Home } from "./pages/Home";

const REPOSITORY_URL = "https://github.com/mhayes853/swift-stream-parsing";
const HOME = formatRoute({ page: "home" });
// Unlinked for now, but still reachable at `#/docs` as its own lazy chunk.
const DocsPage = lazy(() => import("./docs/DocsPage").then((module) => ({ default: module.DocsPage })));

export function App() {
  const route = useRoute();
  const { theme, toggleTheme } = useTheme();
  const { page } = route;
  const section = route.page === "docs" ? route.section : null;

  const wanted = useRef<SectionId | null>(null);
  const openSection = (id: SectionId) => {
    if (page === "home") return scrollToSection(id);
    wanted.current = id;
    window.location.hash = HOME;
  };

  useEffect(() => {
    if (page === "home" && wanted.current !== null) {
      scrollToSection(wanted.current, "instant");
      wanted.current = null;
      return;
    }
    // A section is the guide's to scroll to.
    if (section === null) window.scrollTo({ top: 0, behavior: "instant" });
  }, [page, section]);

  return (
    <>
      <Backdrop />
      <TopBar page={page} repository={REPOSITORY_URL} theme={theme} onSection={openSection} onToggleTheme={toggleTheme} />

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
