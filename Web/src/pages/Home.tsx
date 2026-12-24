import { Code } from "../components/highlight";
import { ThroughputChart } from "../components/ThroughputChart";
import { formatRoute } from "../lib/route";
import { Walkthrough } from "../walkthrough/Walkthrough";

// The dependency from the README's installation section, without its optional traits.
const DEPENDENCY = `.package(
  url: "https://github.com/mhayes853/swift-stream-parsing",
  from: "0.5.0"
)`;

export function Home() {
  return (
    <>
      <header className="lede">
        <h1>Incremental JSON parsing for Swift</h1>
        <p>
          Parses JSON that has not finished arriving. The value being built is readable between
          chunks.
        </p>
      </header>

      <Walkthrough />

      <ThroughputChart />

      <section className="install" aria-labelledby="install-title">
        <div className="install-head">
          <h2 id="install-title">Install</h2>
          <a href={formatRoute({ page: "docs", section: null })}>Read the docs</a>
        </div>
        <Code language="swift">{DEPENDENCY}</Code>
      </section>
    </>
  );
}
