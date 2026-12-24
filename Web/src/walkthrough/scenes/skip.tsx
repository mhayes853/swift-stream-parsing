import { cx } from "../../lib/cx";
import { utf8Glyphs } from "../lib/format";
import type { SceneContext, SceneFrame, SceneModule } from "../lib/scene";
import { mark } from "../lib/scene";
import { Stack } from "../parts";
import type { SceneOf, Skip, SkipStep } from "../types";

// Skipping a value the type has no member for. Only brackets are counted; a string is stepped
// over by the scanner that finds its closing quote and a number by the one that finds its end,
// and neither is decoded.

/** The walk as it is drawn: the literal's bytes are stepped one at a time by the parser, and
 *  drawn as one hop. */
export interface SkipHop {
  action: string;
  scanner?: string;
  from: number;
  to: number;
  depthBefore: number;
  depthAfter: number;
  emits: boolean;
}

export function skipHops(skip: Skip): SkipHop[] {
  const out: SkipHop[] = [];
  for (const step of skip.steps) {
    const last = out[out.length - 1];
    if (step.action === "literal" && last?.action === "literal" && last.to === step.offset) {
      last.to = step.next;
      continue;
    }
    out.push(hop(step));
  }
  return out;
}

function hop(step: SkipStep): SkipHop {
  return {
    action: step.action,
    scanner: step.scanner,
    from: step.offset,
    to: step.next,
    depthBefore: step.depthBefore,
    depthAfter: step.depthAfter,
    emits: step.emits
  };
}

function note(h: SkipHop): string {
  switch (h.action) {
    case "string": return "A string. The scanner finds its closing quote; the content is not validated or copied.";
    case "number": return "A number. The scanner finds where it ends; it is not converted.";
    case "literal": return "A literal. Its bytes are stepped over.";
    case "open": return `A bracket opens: depth ${h.depthAfter}.`;
    case "close": return `A bracket closes: depth ${h.depthAfter}.`;
    case "done": return `The bracket that closes the skipped value: depth ${h.depthAfter}. This is the only call the sink receives.`;
    default: return "Not a bracket, so nothing is counted.";
  }
}

function frames(scene: SceneOf<"skip">): SceneFrame[] {
  return skipHops(scene.skip).map((h) => ({
    op: h.scanner ?? (h.action === "done" ? "endObject" : h.action),
    note: note(h),
    marks: [...mark(scene, h.from, h.to, "cursor"), ...mark(scene, h.to, h.to + 1, "next")]
  }));
}

function View({ scene, frame, context }: { scene: SceneOf<"skip">; frame: number; context: SceneContext }) {
  const s = scene.skip;
  const hops = skipHops(s);
  const origin = scene.origin ?? 0;
  const bytes = context.trace.bytes.slice(origin + s.from, origin + s.end);
  const glyphs = utf8Glyphs(bytes);
  // The depth under each byte, as the walk has established it so far.
  const maxDepth = Math.max(...hops.map((h) => Math.max(h.depthBefore, h.depthAfter)));
  return (
    <Stack label="Skip walk">
      <div className="wt-skip" style={{ gridTemplateColumns: `repeat(${bytes.length}, minmax(0, 1fr))` }}>
        {bytes.map((_, i) => {
          const offset = s.from + i;
          const at = hops.findIndex((h) => offset >= h.from && offset < h.to);
          const h = hops[at];
          const reached = at !== -1 && at <= frame;
          const depth = h ? (offset === h.to - 1 ? h.depthAfter : h.depthBefore) : 0;
          return (
            <div key={i} className={cx("wt-skip-col", reached && "reached", at === frame && "now", h && `a-${h.action}`)}>
              <span className="wt-skip-byte">{glyphs[i]}</span>
              <span className="wt-skip-depth" aria-hidden="true">
                {Array.from({ length: maxDepth }, (_, level) => (
                  <i key={level} className={cx(reached && level < depth && "on")} />
                ))}
              </span>
            </div>
          );
        })}
      </div>
      <p className="wt-skip-legend">
        <span>
          skipping <code>"{s.key}"</code>
        </span>
        <span>
          depth <strong>{hops[Math.min(frame, hops.length - 1)].depthAfter}</strong>
        </span>
        <span>
          sink calls <strong>{hops.slice(0, frame + 1).filter((h) => h.emits).length}</strong>
        </span>
      </p>
    </Stack>
  );
}

export const skip: SceneModule<"skip"> = { title: () => "consumeSkipRun", frames, View };
