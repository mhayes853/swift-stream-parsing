import type { ComponentType } from "react";
import type { LookId } from "../lib/look";
import type { WalkthroughTrace } from "../walkthrough/types";
import flow from "./flow";
import tape from "./tape";
import wire from "./wire";

/** The parts of the page a look draws its own way. Everything else is the same markup under
 *  that look's variables and rules. */
export interface LookParts {
  /** The hero's demo: the recording, fed a byte at a time. It labels the region the bytes are
   *  drawn in "Bytes on the wire", whatever it draws them as. */
  Demo: ComponentType<{ trace: WalkthroughTrace }>;
  /** Illustration beside the headline. */
  Illustration?: ComponentType;
  /** Mounted once beside the page: a backdrop behind it, a status bar over it. */
  Ambient?: ComponentType;
  /** Drawn between two sections of the home page, named for the one it opens. */
  Divider?: ComponentType<{ label: string }>;
}

export const PARTS: Record<LookId, LookParts> = { tape, wire, flow };
