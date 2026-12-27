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
    unit: "Time per chunk, median",
    basics: "A document arrives in chunks. The app reads one field after each chunk and gets the finished model at the end. This is all the work for the document divided by its number of chunks, without any waiting for the network."
  },
  allocations: {
    title: "Memory requests while a document arrives",
    unit: "Allocations per chunk",
    basics: "The same streams as Stream time, counting how often the code asks the system for memory. The count runs from the first chunk to the finished model and is divided by the number of chunks."
  }
};

export function ThroughputChart() {
  const [metric, setMetric] = useState<Metric>("decode");
  const [expanded, setExpanded] = useState(false);
  const { bulk, rows, ticks, series } = chart(metric);
  const { title, unit, basics } = measures[metric];
  const visible = expanded ? rows : rows.slice(0, 4);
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
                {points.map(({ name, label, position, omitted }, index) => (
                  <div className="chart-reading" key={name} data-series={index}>
                    {series.length > 1 && <span className="series-name">{name}</span>}
                    <span className="chart-track">
                      {position === null ? <em>{omitted}</em>
                        : bulk ? <i className="chart-bar" style={{ width: `${position}%` }} />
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
                  {points.map((p) => <td key={p.name}>{p.omitted ? `${p.label}: ${p.omitted}` : p.label}</td>)}
                </tr>
              ))}
            </tbody>
          </table>
        </div>
        <button className="chart-expand" aria-expanded={expanded} onClick={() => setExpanded(!expanded)}>
          {expanded ? "Show fewer payloads" : `Show all ${rows.length} payloads`}
          <span aria-hidden="true">{expanded ? "−" : "+"}</span>
        </button>
      </div>
      <div className="throughput-caption">
        <div>
          {bulk ? (
            <p>Each document is passed in one call. One megabyte is 1,000,000 bytes.</p>
          ) : (
            <>
              <p>The Qwen documents arrive 1 to 32 bytes at a time, like model tokens. The rest arrive 1,400 bytes at a time, about one network packet. All three readers receive the same chunks and finish with the same model.</p>
              <p>PartialJSONDecoder 1.0.2 decodes everything again after each chunk, so its time grows with the square of the document. It was not run where one document takes over a minute. On Twitter it fails at a string whose first character combines with the opening quote.</p>
              {metric === "time" ? (
                <p>PartialJSONDecoder’s times for LLM message and Twitter escaped are a single pass each.</p>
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
