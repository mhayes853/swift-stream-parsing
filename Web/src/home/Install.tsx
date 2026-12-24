import { useId, useState } from "react";
import { Code } from "../components/highlight";
import { formatRoute } from "../lib/route";

// The dependency from the README's installation section, without its optional traits.
export const DEPENDENCY = `.package(
  url: "https://github.com/mhayes853/swift-stream-parsing",
  from: "0.5.0"
)`;

export function Install() {
  const heading = useId();
  const [copied, setCopied] = useState(false);
  const copy = async () => {
    try {
      await navigator.clipboard.writeText(DEPENDENCY);
      setCopied(true);
      window.setTimeout(() => setCopied(false), 1600);
    } catch {
      // No clipboard permission: the text is on screen to select.
    }
  };
  return (
    <section className="install" aria-labelledby={heading}>
      <div className="section-head">
        <p className="eyebrow">Install</p>
        <h2 id={heading}>
          Add it to <span className="hot-text">your package.</span>
        </h2>
      </div>
      <div className="terminal">
        <div className="terminal-bar">
          <span className="terminal-dots" aria-hidden="true">
            <i />
            <i />
            <i />
          </span>
          <span className="terminal-name">Package.swift</span>
          <button onClick={copy} aria-live="polite">
            {copied ? "Copied" : "Copy"}
          </button>
        </div>
        <Code language="swift">{DEPENDENCY}</Code>
      </div>
      <a className="cta" href={formatRoute({ page: "docs", section: null })}>
        Read the docs <span aria-hidden="true">→</span>
      </a>
    </section>
  );
}
