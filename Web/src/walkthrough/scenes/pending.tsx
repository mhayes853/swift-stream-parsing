import type { SceneFrame, SceneModule } from "../lib/scene";
import { Stack } from "../parts";
import type { Scene, SceneKind } from "../types";

// Stands in for a scene whose drawing is not written yet: one frame, showing what was recorded.

export function pending<K extends SceneKind>(kind: K): SceneModule<K> {
  const frames = (): SceneFrame[] => [{ op: kind, note: "", marks: [] }];
  function View({ scene }: { scene: Scene }) {
    const payload = (scene as unknown as Record<string, unknown>)[kind];
    return (
      <Stack label={kind}>
        <pre className="wt-pending">{JSON.stringify(payload, null, 1).slice(0, 1200)}</pre>
      </Stack>
    );
  }
  return { title: () => kind, frames, View } as SceneModule<K>;
}
