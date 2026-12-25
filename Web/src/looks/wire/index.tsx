import type { LookParts } from "../parts";
import { Hud } from "./Hud";
import { Ticker } from "./Ticker";
import { WireDemo } from "./WireDemo";
import "./look.css";

const parts: LookParts = { Demo: WireDemo, Ambient: Hud, Divider: Ticker };
export default parts;
