import benchmarks from "../../content/benchmarks.json";
import { type Benchmarks, caption, chartGroups, formatValue, percentOf } from "../lib/throughput";
import { Arrive } from "../fx/Arrive";
import "./throughput.css";

const data = benchmarks as Benchmarks;
const { groups, scale } = chartGroups(data);

// The landing page's one measurement: throughput on the benchmark payloads.
export function ThroughputChart() {
  return (
    <section className="throughput" aria-label="Throughput">
      <div className="section-head">
        <p className="eyebrow">Throughput</p>
        <h2>
          <Arrive>Megabytes</Arrive>{" "}
          <span className="hot-text">
            <Arrive>per second.</Arrive>
          </span>
        </h2>
      </div>
      <ul className="throughput-legend">
        {data.series.map((series) => (
          <li key={series.id}>
            <span className="throughput-swatch" data-series={series.id} aria-hidden="true" />
            <span>
              <strong>{series.name}</strong>: {series.description}
            </span>
          </li>
        ))}
      </ul>

      {/* The table below carries the same values for screen readers. */}
      <div className="throughput-chart" aria-hidden="true">
        <div className="throughput-grid">
          {scale.ticks.map((tick) => (
            <span key={tick} style={{ left: `${percentOf(tick, scale)}%` }} />
          ))}
        </div>
        {groups.map(({ payload, bars }) => (
          <div className="throughput-group" key={payload.name}>
            <div className="throughput-label">
              <span className="throughput-name">{payload.name}</span>
              <span className="throughput-note">{payload.note}</span>
            </div>
            <div className="throughput-bars">
              {bars.map(({ series, value, percent }) => (
                <div className="throughput-bar" key={series.id}>
                  <span className="throughput-fill" data-series={series.id} style={{ width: `${percent}%` }} />
                  <span className="throughput-value">
                    <b>{formatValue(value)}</b> {series.tag}
                  </span>
                </div>
              ))}
            </div>
          </div>
        ))}
        <div className="throughput-axis">
          {scale.ticks.map((tick) => (
            <span key={tick} style={{ left: `${percentOf(tick, scale)}%` }}>
              {formatValue(tick)}
            </span>
          ))}
          <span className="throughput-unit">{data.unit}</span>
        </div>
      </div>

      {/* The same numbers as a table, for a screen reader. Hidden by its wrapper: a table
          itself ignores `overflow` and widens the page to fit its cells. */}
      <div className="throughput-table">
        <table>
          <caption>Throughput in {data.unit}</caption>
          <thead>
            <tr>
              <th scope="col">Payload</th>
              {data.series.map((series) => (
                <th scope="col" key={series.id}>{series.name}</th>
              ))}
            </tr>
          </thead>
          <tbody>
            {data.payloads.map((payload) => (
              <tr key={payload.name}>
                <th scope="row">
                  {payload.name}: {payload.note}
                </th>
                {data.series.map(({ id }) => {
                  const value = payload.values[id];
                  return <td key={id}>{value === undefined ? "Not recorded" : formatValue(value)}</td>;
                })}
              </tr>
            ))}
          </tbody>
        </table>
      </div>

      <p className="throughput-caption">{caption(data)}</p>
      <p className="throughput-caption">A payload with one bar has no raw row in the source table.</p>
    </section>
  );
}
