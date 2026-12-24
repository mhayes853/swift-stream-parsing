import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import { App } from "./App";
// Self-hosted, so the page makes no request to a font service.
import "@fontsource-variable/geist";
import "@fontsource-variable/jetbrains-mono";
import "@fontsource-variable/martian-mono/wdth.css";
import "@fontsource-variable/bricolage-grotesque/wdth.css";
import "@fontsource-variable/archivo/wdth.css";
import "@fontsource-variable/sora";
import "@fontsource-variable/space-grotesk";
import "@fontsource-variable/unbounded";
import "./styles.css";
// Each look's variables; the document's `data-look` picks which apply. A look's own rules come
// in with its parts (`src/looks/parts.ts`).
import "./looks/tape/tokens.css";
import "./looks/wire/tokens.css";
import "./looks/flow/tokens.css";

createRoot(document.getElementById("root")!).render(
  <StrictMode>
    <App />
  </StrictMode>
);
