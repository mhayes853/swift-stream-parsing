import { useState } from "react";
import data from "../../content/benchmarks.json";
import { chart, type Metric, metrics, summaries } from "../lib/throughput";
import { Arrive } from "../fx/Arrive";
import "./throughput.css";

const repository = `https://github.com/mhayes853/swift-stream-parsing/blob/${data.source.revision}`;
// What is timed or counted, said before the numbers.
const measures = {
  decode: {
    title: "A whole document into a Swift model",
    unit: "MB/s, median",
    basics: "A complete JSON document goes in and a finished Swift model comes out. The time covers parsing the text and building every value in the model."
  },
  raw: {
    title: "The parser on its own",
    unit: "MB/s, median",
    basics: "The parser reads a complete JSON document and reports every key and value to code that only counts them. No values are stored and no Swift model is built."
  },
  time: {
    title: "A document read while it arrives",
    unit: "Time per document, median",
    basics: "A document arrives in chunks of 1 to 32 bytes. The app reads one field as the chunks come in and gets the finished model at the end. The time is all the work for one document, without any waiting for the network."
  },
  allocations: {
    title: "Memory requests while a document arrives",
    unit: "Allocations per document",
    basics: "The same stream as Stream time, counting how often the code asks the system for memory, from the first chunk to the finished model."
  }
};

export function ThroughputChart() {
  const [metric, setMetric] = useState<Metric>("decode");
  const [expanded, setExpanded] = useState(false);
  const { bulk, rows, ticks, series } = chart(metric);
  const { title, unit, basics } = measures[metric];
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
          <h3>{title}</h3>
          <span>{unit} · {bulk ? "Higher is better →" : "← Lower is better · Log scale"}</span>
          <p>{basics}</p>
          {series.length > 1 && (
            <dl className="chart-legend">
              {series.map(({ name, api, description }, index) => (
                <div key={name} data-series={index}>
                  <dt>{name}{api && <> <code>{api}</code></>}</dt>
                  <dd>{description}</dd>
                </div>
              ))}
            </dl>
          )}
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
                {points.map(({ name, label, position }, index) => (
                  <div className="chart-reading" key={name} data-series={index}>
                    {series.length > 1 && <span className="series-name">{name}</span>}
                    <span className="chart-track">
                      {bulk ? <i className="chart-bar" style={{ width: `${position}%` }} />
                        : <i className="chart-point" style={{ left: `${position}%` }} />}
                    </span>
                    <b>{label}</b>
                  </div>
                ))}
              </div>
            </div>
          ))}
        </div>
        <div className="sr-only">
          <table>
            <caption>{title}: {unit}</caption>
            <thead>
              <tr>
                <th scope="col">Payload</th>
                {series.map(({ name }) => <th scope="col" key={name}>{name}</th>)}
              </tr>
            </thead>
            <tbody>
              {visible.map(({ name, note, points }) => (
                <tr key={name + note}>
                  <th scope="row">{name}, {note}</th>
                  {points.map((p) => <td key={p.name}>{p.label}</td>)}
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
          {bulk ? (
            <p>Each document is passed in one call. One megabyte is 1,000,000 bytes.</p>
          ) : (
            <>
              <p>All three receive the same chunks and finish with the same model. PartialJSONDecoder is version 1.0.2.</p>
              {metric === "time" ? (
                <p>Reading every chunk yielded only 3 timing samples for edits and 10 for the response with PartialJSONDecoder.</p>
              ) : (
                <p>Allocations are counted in a separate build from the timings.</p>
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
