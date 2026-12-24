import benchmarks from "../../content/benchmarks.json";
import { formatRoute } from "../lib/route";
import { type Benchmarks, formatValue, headlines } from "../lib/throughput";
import type { WalkthroughTrace } from "../walkthrough/types";
import { ByteStream } from "./ByteStream";
import { StreamDemo } from "./StreamDemo";

const data = benchmarks as Benchmarks;
const REPOSITORY_URL = "https://github.com/mhayes853/swift-stream-parsing";

/** Scrolls to a section of the home page. Not a link: `#name` would be read as a route. */
export function scrollToSection(id: string) {
  document.getElementById(id)?.scrollIntoView({ behavior: "smooth", block: "start" });
}

export function Hero({ trace }: { trace: WalkthroughTrace | null }) {
  return (
    <header className="hero">
      <div className="hero-backdrop" aria-hidden="true">
        <div className="aurora a" />
        <div className="aurora b" />
        {trace && <ByteStream bytes={trace.bytes} />}
      </div>

      <div className="hero-copy">
        <p className="eyebrow">Incremental JSON parsing for Swift</p>
        <h1>
          Parse JSON that <span className="hot-text">hasn’t finished arriving.</span>
        </h1>
        <p className="hero-sub">
          Feed the parser bytes as they come off the wire. The value it is building is readable after every
          chunk, down to the last byte received.
        </p>
        <div className="hero-actions">
          <button className="cta primary" onClick={() => scrollToSection("walkthrough")}>
            <span aria-hidden="true">▶</span> Watch it parse
          </button>
          <a className="cta" href={formatRoute({ page: "docs", section: null })}>
            Read the docs
          </a>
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

      <div className="hero-demo">{trace ? <StreamDemo trace={trace} /> : <div className="demo skeleton" aria-busy="true" />}</div>
    </header>
  );
}
