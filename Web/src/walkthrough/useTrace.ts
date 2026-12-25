import { useEffect, useState } from "react";
import { loadJSON } from "../data";
import type { WalkthroughTrace } from "./types";

export interface LoadedTrace {
  trace: WalkthroughTrace | null;
  failure: string | null;
}

/** Fetches the recording once for whoever on the page draws from it. */
export function useTrace(): LoadedTrace {
  const [state, setState] = useState<LoadedTrace>({ trace: null, failure: null });
  useEffect(() => {
    let live = true;
    loadJSON<WalkthroughTrace>("walkthrough.json").then(
      (trace) => live && setState({ trace, failure: null }),
      (error: unknown) => live && setState({ trace: null, failure: error instanceof Error ? error.message : String(error) })
    );
    return () => {
      live = false;
    };
  }, []);
  return state;
}
