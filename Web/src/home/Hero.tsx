import benchmarks from "../../content/benchmarks.json";
import { type Benchmarks, formatValue, headlines } from "../lib/throughput";
import type { WalkthroughTrace } from "../walkthrough/types";
import { FlowDemo } from "../flow/Demo";
import { River } from "../flow/River";

const data = benchmarks as Benchmarks;
const REPOSITORY_URL = "https://github.com/mhayes853/swift-stream-parsing";

/** Scrolls to a section of the home page. Not a link: `#name` would be read as a route. */
export function scrollToSection(id: string, behavior: ScrollBehavior = "smooth") {
  document.getElementById(id)?.scrollIntoView({ behavior, block: "start" });
}

export function Hero({ trace }: { trace: WalkthroughTrace | null }) {
  return (
    <header className="hero">
      <div className="hero-copy">
        <h1>
          Parse JSON that <span className="hot-text">hasn’t finished arriving.</span>
        </h1>
        <River />
        <p className="hero-sub">
          Feed the parser bytes as they come off the wire. The value it is building is readable after every chunk, down
          to the last byte received.
        </p>
        <div className="hero-actions">
          <button className="cta primary" onClick={() => scrollToSection("walkthrough")}>
            <span aria-hidden="true">▶</span> Watch it parse
          </button>
          <a className="cta" href={REPOSITORY_URL}>
            GitHub
          </a>
        </div>
        <dl className="hero-stats">
          {headlines(data).map(({ value, payload, series }) => (
            <div key={`${payload.name}-${series.id}`}>
              <dt>
                {payload.name}, {series.name.toLowerCase()}
              </dt>
              <dd>
                <b className="hot-text">{formatValue(value)}</b> {data.unit}
              </dd>
            </div>
          ))}
          <div className="hero-stats-source">
            <button onClick={() => scrollToSection("throughput")}>
              {data.machine} · all {data.payloads.length} payloads ↓
            </button>
          </div>
        </dl>
      </div>

      <div className="hero-demo">{trace ? <FlowDemo trace={trace} /> : <div className="demo skeleton" aria-busy="true" />}</div>
    </header>
  );
}
