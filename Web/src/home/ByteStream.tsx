import { useEffect, useRef } from "react";
import { prefersReducedMotion } from "./useInView";

// The hero's backdrop: the recording's own bytes, in hex, drifting past in rows at different
// speeds, with a few packets running along them. Each row is drawn once to an offscreen strip
// and then only moved, so a frame is a handful of blits rather than thousands of glyphs.

const ROW = 26;
const CELL = 30;

interface Row {
  y: number;
  speed: number;
  start: number;
  alpha: number;
}

interface Packet {
  row: number;
  x: number;
  speed: number;
  length: number;
  hot: boolean;
}

function strip(bytes: number[], from: number, color: string, font: string, scale: number): HTMLCanvasElement {
  const canvas = document.createElement("canvas");
  canvas.width = bytes.length * CELL * scale;
  canvas.height = ROW * scale;
  const context = canvas.getContext("2d");
  if (!context) return canvas;
  context.scale(scale, scale);
  context.font = font;
  context.fillStyle = color;
  context.textBaseline = "middle";
  for (let i = 0; i < bytes.length; i++) {
    const byte = bytes[(from + i) % bytes.length];
    context.fillText(byte.toString(16).toUpperCase().padStart(2, "0"), i * CELL, ROW / 2);
  }
  return canvas;
}

export function ByteStream({ bytes }: { bytes: number[] }) {
  const ref = useRef<HTMLCanvasElement>(null);

  useEffect(() => {
    const canvas = ref.current;
    const context = canvas?.getContext("2d");
    if (!canvas || !context || bytes.length === 0) return;

    let width = 0;
    let height = 0;
    let rows: Row[] = [];
    let packets: Packet[] = [];
    let strips: HTMLCanvasElement[] = [];
    let colors = { text: "#888", data: "#3df", hot: "#f63" };
    let frame = 0;
    let last = 0;
    let visible = true;
    const scale = Math.min(window.devicePixelRatio || 1, 2);
    const still = prefersReducedMotion();

    const readColors = () => {
      const style = getComputedStyle(document.documentElement);
      colors = {
        text: style.getPropertyValue("--text-muted").trim() || colors.text,
        data: style.getPropertyValue("--series-1").trim() || colors.data,
        hot: style.getPropertyValue("--series-2").trim() || colors.hot
      };
      const font = `500 12px ${style.getPropertyValue("--font-mono") || "monospace"}`;
      // A few distinct strips, each starting somewhere else in the document.
      strips = [0, 37, 91, 150, 203].map((from) => strip(bytes, from % bytes.length, colors.text, font, scale));
    };

    const layout = () => {
      const box = canvas.getBoundingClientRect();
      width = box.width;
      height = box.height;
      canvas.width = Math.round(width * scale);
      canvas.height = Math.round(height * scale);
      const count = Math.ceil(height / ROW);
      rows = Array.from({ length: count }, (_, i) => ({
        y: i * ROW,
        // Deterministic, so the backdrop does not reshuffle on every resize.
        speed: 10 + ((i * 37) % 23),
        start: (i * 173) % (bytes.length * CELL),
        alpha: 0.1 + ((i * 53) % 10) / 55
      }));
      packets = Array.from({ length: Math.max(4, Math.round(count / 3)) }, (_, i) => ({
        row: (i * 7 + 2) % count,
        x: ((i * 397) % 1000) / 1000 * width,
        speed: 140 + ((i * 61) % 180),
        length: 3 + (i % 4),
        hot: i % 3 === 0
      }));
    };

    const draw = (now: number) => {
      const elapsed = last === 0 ? 0 : Math.min(now - last, 64) / 1000;
      last = now;
      context.setTransform(scale, 0, 0, scale, 0, 0);
      context.clearRect(0, 0, width, height);
      const period = bytes.length * CELL;
      for (const [i, row] of rows.entries()) {
        row.start = (row.start + row.speed * elapsed) % period;
        const image = strips[i % strips.length];
        context.globalAlpha = row.alpha;
        for (let x = -row.start; x < width; x += period) {
          context.drawImage(image, x, row.y, period, ROW);
        }
      }
      for (const packet of packets) {
        packet.x += packet.speed * elapsed;
        if (packet.x - packet.length * CELL > width) packet.x = -20;
        const color = packet.hot ? colors.hot : colors.data;
        const tail = packet.x - packet.length * CELL;
        const gradient = context.createLinearGradient(tail, 0, packet.x, 0);
        gradient.addColorStop(0, "transparent");
        gradient.addColorStop(1, color);
        context.globalAlpha = 0.55;
        context.fillStyle = gradient;
        context.fillRect(tail, rows[packet.row % rows.length].y + ROW / 2 - 1, packet.length * CELL, 2);
        context.globalAlpha = 0.9;
        context.fillStyle = color;
        context.fillRect(packet.x - 3, rows[packet.row % rows.length].y + ROW / 2 - 2, 4, 4);
      }
      context.globalAlpha = 1;
      if (!still && visible) frame = requestAnimationFrame(draw);
    };

    const start = () => {
      cancelAnimationFrame(frame);
      last = 0;
      frame = requestAnimationFrame(draw);
    };

    readColors();
    layout();
    start();

    const resize = new ResizeObserver(() => {
      layout();
      start();
    });
    resize.observe(canvas);
    // The theme toggle changes the palette the strips were drawn in.
    const theme = new MutationObserver(() => {
      readColors();
      start();
    });
    theme.observe(document.documentElement, { attributes: true, attributeFilter: ["data-theme"] });
    const watch =
      typeof IntersectionObserver === "undefined"
        ? null
        : new IntersectionObserver(([entry]) => {
            visible = entry.isIntersecting;
            if (visible) start();
          });
    watch?.observe(canvas);

    return () => {
      cancelAnimationFrame(frame);
      resize.disconnect();
      theme.disconnect();
      watch?.disconnect();
    };
  }, [bytes]);

  return <canvas ref={ref} className="byte-stream" aria-hidden="true" />;
}
