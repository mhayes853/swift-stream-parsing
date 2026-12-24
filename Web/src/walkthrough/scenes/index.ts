import type { SceneContext, SceneFrame, SceneModule, SceneRegistry } from "../lib/scene";
import type { Scene, SceneKind } from "../types";
import { carry } from "./carry";
import { conversion } from "./conversion";
import { escape } from "./escape";
import { keyMatch } from "./keyMatch";
import { literal } from "./literal";
import { numberScan } from "./numberScan";
import { numberWalk } from "./numberWalk";
import { shortInteger } from "./shortInteger";
import { skip } from "./skip";
import { stringRun } from "./stringRun";
import { transition } from "./transition";
import { utf8 } from "./utf8";
import { whitespace } from "./whitespace";

export const scenes: SceneRegistry = {
  transition,
  carry,
  whitespace,
  stringRun,
  utf8,
  escape,
  keyMatch,
  numberScan,
  shortInteger,
  numberWalk,
  conversion,
  literal,
  skip
};

/** The module for a scene, with the kind erased: the registry is indexed by the scene's own kind,
 *  so the pairing holds even though the type system cannot follow it through the lookup. */
export function moduleFor(scene: Scene): SceneModule<SceneKind> {
  return scenes[scene.kind] as unknown as SceneModule<SceneKind>;
}

export function framesOf(scene: Scene, context: SceneContext): SceneFrame[] {
  return moduleFor(scene).frames(scene, context);
}
