import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import { App } from "./App";
// Self-hosted, so the page makes no request to a font service.
import "@fontsource-variable/geist";
import "@fontsource-variable/jetbrains-mono";
import "@fontsource-variable/martian-mono/wdth.css";
import "@fontsource-variable/newsreader";
import "@fontsource-variable/newsreader/wght-italic.css";
import "@fontsource-variable/inter";
import "./styles.css";
// One file per look; the document's `data-look` picks which applies.
import "./looks/paper.css";
import "./looks/blueprint.css";
import "./looks/clean.css";
import "./looks/terminal.css";
import "./looks/night.css";

createRoot(document.getElementById("root")!).render(
  <StrictMode>
    <App />
  </StrictMode>
);
