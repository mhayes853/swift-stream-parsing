import { glyph, hex } from "../lib/format";
import type { SceneContext, SceneFrame, SceneModule } from "../lib/scene";
import { mark } from "../lib/scene";
import { ContainerBits, Stack, StatePill } from "../parts";
import type { SceneOf } from "../types";

// One rung of the ladder: a structural byte moves the parser from one state to another and, for a
// bracket, pushes or pops one bit of the container register.

function note(scene: SceneOf<"transition">, context: SceneContext): string {
  const t = scene.transition;
  const byte = String.fromCharCode(t.byte);
  const disposition = context.step.calls.find((c) => c.disposition !== undefined)?.disposition;
  switch (byte) {
    case "{":
    case "[": {
      const what = byte === "{" ? "a 1, for an object" : "a 0, for an array";
      const pushed = `Depth ${t.depthAfter}: the container register gains ${what}.`;
      return disposition === "skip"
        ? `${pushed} The sink has no member for this key and answers skip, so nothing inside is reported.`
        : `${pushed} The sink answers stream.`;
    }
    case "}":
    case "]":
      if (t.depthAfter === 0) return "Depth 0: the top-level value is closed.";
      return `Depth ${t.depthAfter}. The bit now on top says the parent is ${
        t.containers[t.containers.length - 1] === 1 ? "an object, so a comma leads to a key" : "an array, so a comma leads to a value"
      }.`;
    case ":":
      return "A key was read, so a value follows.";
    default:
      return t.after === "key" ? "Inside an object, so a key follows." : "Inside an array, so a value follows.";
  }
}

function frames(scene: SceneOf<"transition">, context: SceneContext): SceneFrame[] {
  return [{ op: `state = ${scene.transition.after}`, note: note(scene, context), marks: mark(scene, 0, 1, "cursor") }];
}

function View({ scene }: { scene: SceneOf<"transition"> }) {
  const t = scene.transition;
  const moved = t.depthAfter !== t.depthBefore ? Math.min(t.depthBefore, t.depthAfter) : undefined;
  return (
    <Stack label="State transition">
      <div className="wt-transition">
        <span className="wt-bigbyte" title={`0x${hex(t.byte)}`}>
          {glyph(t.byte)}
        </span>
        <StatePill state={t.before} />
        <span className="wt-arrow" aria-hidden="true">
          →
        </span>
        <StatePill state={t.after} phase="now" />
        <span className="wt-transition-depth">
          <span className="wt-dim">depth {t.depthAfter}</span>
          <ContainerBits key={t.depthAfter} containers={t.containers} changed={t.depthAfter > t.depthBefore ? moved : undefined} />
        </span>
      </div>
    </Stack>
  );
}

export const transition: SceneModule<"transition"> = { title: () => "ladder", frames, View };
