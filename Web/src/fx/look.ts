import { createContext, useContext } from "react";
import { DEFAULT_LOOK, type LookId } from "../lib/look";

/** The look the page is drawn in, for the components that are drawn differently in each. */
export const LookContext = createContext<LookId>(DEFAULT_LOOK);
export const useLookId = () => useContext(LookContext);
