import { useMemo } from "react";
import { punchMask } from "./Punched";

/** A length of tape between two sections, punched with the name of the one it opens. It slides
 *  as the page scrolls. */
export function TapeRule({ label }: { label: string }) {
  const mask = useMemo(() => punchMask(label.toUpperCase(), 14), [label]);
  return (
    <div className="tape-rule" aria-hidden="true">
      <span className="tape-rule-leader">{label}</span>
      <span className="tape-rule-strip" style={{ "--mask": mask.url, "--mask-width": `${mask.width}px`, "--mask-height": `${mask.height}px` } as React.CSSProperties} />
    </div>
  );
}
