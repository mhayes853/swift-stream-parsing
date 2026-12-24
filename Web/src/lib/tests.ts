import type { ChunkCutTrace, Delivery } from "../types";

export interface CutSummary {
  at: number;
  head: number;
  tail: number;
  both: number;
  /** The token the cut runs through, when one does. */
  straddling?: number;
}

/**
 * What one cut does to the tokens. The straddling token is the first one not delivered wholly by
 * the first call -- the one whose bytes the cut runs through, or the one it lands just before.
 */
export function cutSummary(trace: ChunkCutTrace, split: number): CutSummary {
  const delivery = trace.splits[split].delivery;
  const count = (d: Delivery) => delivery.filter((x) => x === d).length;
  const firstNotHead = delivery.findIndex((d) => d !== "head");
  return {
    at: trace.splits[split].at,
    head: count("head"),
    tail: count("tail"),
    both: count("both"),
    straddling: firstNotHead === -1 ? undefined : firstNotHead
  };
}
