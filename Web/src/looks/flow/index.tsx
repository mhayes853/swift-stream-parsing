import type { LookParts } from "../parts";
import { Backdrop } from "./Backdrop";
import { FlowDemo } from "./Demo";
import { Divider } from "./Divider";
import { River } from "./River";
import "./look.css";

const parts: LookParts = { Demo: FlowDemo, Illustration: River, Ambient: Backdrop, Divider };
export default parts;
