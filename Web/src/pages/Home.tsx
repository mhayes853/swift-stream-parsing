import { ThroughputChart } from "../components/ThroughputChart";
import { Arrive } from "../fx/Arrive";
import { useLookId } from "../fx/look";
import { Hero } from "../home/Hero";
import { Install } from "../home/Install";
import "../home/home.css";
import { PARTS } from "../looks/parts";
import { Walkthrough } from "../walkthrough/Walkthrough";
import { useTrace } from "../walkthrough/useTrace";

export function Home() {
  // One fetch: the hero's loop and the walkthrough play the same recording.
  const { trace, failure } = useTrace();
  const { Divider } = PARTS[useLookId()];
  return (
    <>
      <Hero trace={trace} />

      {Divider && <Divider label="Walkthrough" />}

      <section id="walkthrough" className="home-section" aria-labelledby="walkthrough-title">
        <div className="section-head">
          <p className="eyebrow">Recorded from the shipped parser</p>
          <h2 id="walkthrough-title">
            <Arrive>Every byte.</Arrive>{" "}
            <span className="hot-text">
              <Arrive>Every instruction.</Arrive>
            </span>
          </h2>
          <p>
            The same {trace ? `${trace.bytes.length} bytes` : "document"}, slowed down. Press play to follow the
            tokens, or step into a kernel to see each instruction it runs.
          </p>
        </div>
        <Walkthrough trace={trace} failure={failure} />
      </section>

      {Divider && <Divider label="Throughput" />}
      <section id="throughput" className="home-section">
        <ThroughputChart />
      </section>

      {Divider && <Divider label="Install" />}
      <Install />
    </>
  );
}
