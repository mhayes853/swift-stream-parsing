import type { LookParts } from "../parts";
import { FlowDemo } from "./Demo";
import { Divider } from "./Divider";
import { Faces } from "./Faces";
import { River } from "./River";
import "./look.css";

/** Beside the page: the river behind it, and the typeface control over it while one is chosen. */
function Ambient() {
  return (
    <>
      <River />
      <Faces />
    </>
  );
}

const parts: LookParts = { Demo: FlowDemo, Ambient, Divider };
export default parts;
