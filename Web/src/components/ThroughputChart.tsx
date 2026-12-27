import { useState } from "react";
import data from "../../content/benchmarks.json";
import { chart, type Metric, metrics, summaries } from "../lib/throughput";
import { Arrive } from "../fx/Arrive";
import "./throughput.css";

const repository = `https://github.com/mhayes853/swift-stream-parsing/blob/${data.source.revision}`;
const measures = {
  decode: "Median throughput in MB/s",
  raw: "Median parsing throughput in MB/s",
  time: "Median time per document",
  allocations: "Allocations per document"
};

export function ThroughputChart() {
  const [metric, setMetric] = useState<Metric>("decode");
  const [expanded, setExpanded] = useState(false);
  const { bulk, rows, ticks, series } = chart(metric);
  const visible = bulk && !expanded ? rows.slice(0, 4) : rows;
  return (
    <section className="throughput" aria-labelledby="benchmarks-title">
      <div className="section-head">
        <h2 id="benchmarks-title">
          <Arrive>Real-world</Arrive>{" "}
          <span className="hot-text"><Arrive>benchmarks</Arrive></span>
        </h2>
        <p>{summaries[metric]}</p>
      </div>
      <div className="benchmark-toolbar">
        <div className="metric-switch" role="group" aria-label="Benchmark metric">
          {(Object.keys(metrics) as Metric[]).map((key) => (
            <button key={key} aria-pressed={metric === key} onClick={() => setMetric(key)}>{metrics[key]}</button>
          ))}
        </div>
        <span>{data.machine} · Swift {data.swift} · Release</span>
      </div>
      <div className="throughput-chart" data-metric={metric} data-bulk={bulk}>
        <div className="chart-summary" aria-live="polite">
          <h3>{measures[metric]}</h3>
          <span>{bulk ? "Higher is better →" : "← Lower is better · Log scale"}</span>
        </div>
        <div aria-hidden="true">
          <div className="chart-axis">
            {ticks.map((tick) => (
              <span key={tick.label} style={{ left: `${tick.position}%` }}>{tick.label}</span>
            ))}
          </div>
          {visible.map(({ name, note, points }) => (
            <div className="throughput-group" key={name + note}>
              <div className="throughput-label">
                <strong>{name}</strong>
                <span>{note}</span>
              </div>
              <div className="chart-readings">
                <div className="chart-grid">
                  {ticks.map((tick) => <i key={tick.label} style={{ left: `${tick.position}%` }} />)}
                </div>
                {points.map(({ name, reading }, index) => reading && (
                  <div className="chart-reading" key={name} data-series={index}>
                    <span className="series-name">{name}</span>
                    <span className="chart-track">
                      {bulk ? <i className="chart-bar" style={{ width: `${reading.position}%` }} />
                        : <i className="chart-point" style={{ left: `${reading.position}%` }} />}
                    </span>
                    <b>{reading.label}</b>
                  </div>
                ))}
              </div>
            </div>
          ))}
        </div>
        <div className="sr-only">
          <table>
            <caption>{measures[metric]}</caption>
            <thead>
              <tr>
                <th scope="col">Payload</th>
                {series.map((name) => <th scope="col" key={name}>{name}</th>)}
              </tr>
            </thead>
            <tbody>
              {visible.map(({ name, note, points }) => (
                <tr key={name + note}>
                  <th scope="row">{name}, {note}</th>
                  {points.map((p) => <td key={p.name}>{p.reading?.label ?? "Not measured"}</td>)}
                </tr>
              ))}
            </tbody>
          </table>
        </div>
        {bulk && (
          <button className="chart-expand" aria-expanded={expanded} onClick={() => setExpanded(!expanded)}>
            {expanded ? "Show fewer payloads" : `Show all ${rows.length} payloads`}
            <span aria-hidden="true">{expanded ? "−" : "+"}</span>
          </button>
        )}
      </div>
      <div className="throughput-caption">
        <div>
          {metric === "decode" ? (
            <p>Each decoder receives the same document in one call. One megabyte is 1,000,000 bytes.</p>
          ) : metric === "raw" ? (
            <>
              <p>Raw sends every event to a sink that counts them. Partial stores values in a @StreamParseable model,
                before conversion to a plain Swift type. It skips objects and arrays the model does not declare, so it can finish ahead of raw.</p>
              <p>Each document is parsed in one call. Twitter full is the same document as Twitter, so it has no raw result of its own.</p>
            </>
          ) : (
            <>
              <p>StreamParsing borrows a view or keeps the latest snapshot. PartialJSONDecoder 1.0.2 repairs and decodes
                the accumulated input. Both receive identical 1–32 byte chunks and finish with the same model.</p>
              {metric === "time" ? (
                <p>Times include all reads and the final decode. Reading every chunk yielded only 3 timing samples for edits and 10 for the response with PartialJSONDecoder.</p>
              ) : (
                <p>A separate build counts allocations over the full stream, including the final decode.</p>
              )}
            </>
          )}
        </div>
        <a href={`${repository}/Benchmarks/README.md#reading-the-results`}>Methodology ↗</a>
      </div>
      <p className="chart-source">Recorded <time>{data.recorded}</time></p>
    </section>
  );
}
