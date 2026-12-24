import type { LookParts } from "../parts";
import { FlowDemo } from "./Demo";
import { Divider } from "./Divider";
import { River } from "./River";
import "./look.css";

const parts: LookParts = { Demo: FlowDemo, Ambient: River, Divider };
export default parts;
