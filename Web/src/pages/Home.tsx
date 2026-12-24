import { ThroughputChart } from "../components/ThroughputChart";
import { Hero } from "../home/Hero";
import { Install } from "../home/Install";
import "../home/home.css";
import { Walkthrough } from "../walkthrough/Walkthrough";
import { useTrace } from "../walkthrough/useTrace";

export function Home() {
  // One fetch: the hero's loop and the walkthrough play the same recording.
  const { trace, failure } = useTrace();
  return (
    <>
      <Hero trace={trace} />

      <section id="walkthrough" className="home-section" aria-labelledby="walkthrough-title">
        <div className="section-head">
          <p className="eyebrow">Recorded from the shipped parser</p>
          <h2 id="walkthrough-title">
            Every byte. <span className="hot-text">Every instruction.</span>
          </h2>
          <p>
            The same {trace ? `${trace.bytes.length} bytes` : "document"}, slowed down. Press play to follow the
            tokens, or step into a kernel to see each instruction it runs.
          </p>
        </div>
        <Walkthrough trace={trace} failure={failure} />
      </section>

      <section id="throughput" className="home-section">
        <ThroughputChart />
      </section>

      <Install />
    </>
  );
}
