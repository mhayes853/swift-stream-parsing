import { useEffect, useRef } from "react";
import { onScrollSignal } from "../fx/scroll";
import { prefersReducedMotion } from "../home/useInView";
import { Braces } from "./Braces";
import { isReceiving } from "./current";
import {
  FULL_EFFORT,
  type Lines,
  type Mote,
  SHORTEST_FRAME,
  type World,
  bracePose,
  courseAngle,
  currentFor,
  drawLines,
  fadeAt,
  moteCount,
  moteSpeed,
  moteY,
  seedMotes,
  stepMote,
  stepRock,
  stepWorld,
  stillWater,
  stir,
  watch
} from "./course";
import { type Ink, LANES, createWater, lineStyles, stepFor } from "./water";

function readInk(): Ink {
  const style = getComputedStyle(document.documentElement);
  const read = (name: string) => style.getPropertyValue(name).trim();
  return {
    glint: read("--flow-glint"),
    glyph: read("--flow-glyph"),
    warm: read("--flow-warm"),
    quick: read("--flow-quick"),
    strength: Number(read("--flow-strength")) || 1
  };
}

/** The river bends around the pointer, runs faster with the scroll and ripples on press. */
export function River() {
  const ref = useRef<HTMLCanvasElement>(null);
  const lineRef = useRef<HTMLCanvasElement>(null);
  const braces = useRef<SVGSVGElement>(null);

  useEffect(() => {
    const canvas = ref.current;
    const lineCanvas = lineRef.current;
    const glass = braces.current;
    const context = canvas && typeof CanvasRenderingContext2D !== "undefined" ? canvas.getContext("2d") : null;
    if (!canvas || !lineCanvas || !context || !glass) return;
    const still = prefersReducedMotion();
    let ink = readInk();
    let world = stillWater(1, 1);
    let water = createWater(lineCanvas);
    let narrow = false;
    let lines: Lines | undefined;
    let visible = typeof IntersectionObserver === "undefined";
    let left = 0;
    let top = 0;
    let motes: Mote[] = [];
    const pointer = { x: 0, y: 0, present: false };
    let handle = 0;
    let before: number | null = null;
    let effort = FULL_EFFORT;

    const draw = () => {
      lines = drawLines(world, LANES, stepFor(world.width), lines);
      context.clearRect(0, 0, world.width, world.height);
      if (water) water.draw(lines, world, ink, narrow);
      else strokeLines(context, world, lines, ink);
      paint(context, world, motes, ink, narrow);
    };

    const resize = () => {
      const box = canvas.getBoundingClientRect();
      const { width, height } = box;
      left = box.left;
      top = box.top + window.scrollY;
      if (!width || !height) return;
      const ratio = Math.min(window.devicePixelRatio || 1, effort.given > 0 ? 1 : 2);
      // A phone's address bar coming and going changes the height alone; the motes stay.
      if (motes.length === 0 || width !== world.width) motes = seedMotes(moteCount(width, height), width);
      world = { ...world, width, height };
      narrow = window.innerWidth <= 800;
      for (const each of [canvas, lineCanvas]) {
        each.width = Math.round(width * ratio);
        each.height = Math.round(height * ratio);
      }
      context.setTransform(ratio, 0, 0, ratio, 0, 0);
      // Setting a size clears a canvas, and the next frame may not come before the page is painted.
      draw();
    };

    const giveUp = () => {
      document.documentElement.dataset.flowGiven = String(effort.given);
      if (effort.given === 2) motes = motes.filter((_, i) => i % 2 === 0);
      resize();
    };

    const lights = glass.querySelectorAll("radialGradient");
    let lastPose = "";
    const tilt = () => {
      const { x, y, open, light } = bracePose(world);
      // Leave the SVG alone once the pointer comes to rest. The river still moves.
      const pose = [x, y, open, light].map((value) => value.toFixed(3)).join(" ");
      if (pose === lastPose) return;
      lastPose = pose;
      glass.style.transform = `perspective(800px) translate(${x * 3}%, ${y * 3}%) rotateX(${y * 16}deg) rotateY(${-x * 20}deg)`;
      glass.style.setProperty("--flow-open", `${open * 4}%`);
      glass.style.setProperty("--flow-light", String(light));
      // Each half has its own coordinates in the 500-unit viewBox. The second
      // is turned through 180 degrees, so its reflection moves the opposite way.
      lights.forEach((gradient, i) => {
        const half = i === 0 ? 250 : -250;
        gradient.setAttribute("cx", String(250 + half * x));
        gradient.setAttribute("cy", String(250 + half * y));
      });
    };

    const tick = (now: number) => {
      handle = requestAnimationFrame(tick);
      if (before !== null && now - before < SHORTEST_FRAME) return;
      const dt = before === null ? 0 : Math.min((now - before) / 1000, 1 / 24);
      const { given } = effort;
      if (before !== null) effort = watch(effort, now - before);
      if (effort.given !== given) giveUp();
      before = now;
      world = { ...world, rock: stepRock(world.rock, { x: pointer.x - left, y: pointer.y + window.scrollY - top }, pointer.present, dt) };
      tilt();
      world = stepWorld(world, dt, currentFor(world.scroll, isReceiving()));
      motes = motes.map((mote) => stepMote(world, mote, dt));
      draw();
    };
    const start = () => {
      if (still || !visible || handle !== 0 || document.hidden) return;
      before = null;
      handle = requestAnimationFrame(tick);
    };
    const stop = () => {
      cancelAnimationFrame(handle);
      handle = 0;
    };

    const move = (event: PointerEvent) => {
      pointer.x = event.clientX;
      pointer.y = event.clientY;
      pointer.present = true;
    };
    const leave = () => {
      pointer.present = false;
    };
    // A finger is only in the water while it is down.
    const lift = (event: PointerEvent) => {
      if (event.pointerType !== "mouse") leave();
    };
    const drop = (event: PointerEvent) => {
      if (!visible) return;
      move(event);
      world = { ...world, ripples: [...world.ripples.slice(-5), { x: event.clientX - left, y: event.clientY + window.scrollY - top, age: 0 }] };
    };
    const visibility = () => (document.hidden || !visible ? stop() : start());
    const observer = typeof IntersectionObserver === "undefined" ? null : new IntersectionObserver(([entry]) => {
      visible = entry.isIntersecting;
      visibility();
    });
    observer?.observe(canvas);
    const sizing = new ResizeObserver(resize);
    sizing.observe(canvas);
    // The browser may take the graphics card away and give it back with nothing on it.
    const lose = (event: Event) => event.preventDefault();
    const restore = () => {
      water = createWater(lineCanvas);
      draw();
    };
    lineCanvas.addEventListener("webglcontextlost", lose);
    lineCanvas.addEventListener("webglcontextrestored", restore);

    const recolour = new MutationObserver(() => {
      ink = readInk();
      if (still) draw();
    });
    recolour.observe(document.documentElement, { attributes: true, attributeFilter: ["data-theme"] });
    const quiet = onScrollSignal(({ y, velocity }) => {
      world = { ...world, bend: y * 0.00052, scroll: velocity };
    });
    window.addEventListener("resize", resize);
    if (!still) {
      window.addEventListener("pointermove", move, { passive: true });
      window.addEventListener("pointerdown", drop, { passive: true });
      window.addEventListener("pointerup", lift, { passive: true });
      window.addEventListener("pointercancel", leave, { passive: true });
      window.addEventListener("blur", leave);
      document.documentElement.addEventListener("pointerleave", leave);
      document.addEventListener("visibilitychange", visibility);
    }
    resize();
    start();

    return () => {
      stop();
      quiet();
      recolour.disconnect();
      observer?.disconnect();
      sizing.disconnect();
      lineCanvas.removeEventListener("webglcontextlost", lose);
      lineCanvas.removeEventListener("webglcontextrestored", restore);
      window.removeEventListener("resize", resize);
      window.removeEventListener("pointermove", move);
      window.removeEventListener("pointerdown", drop);
      window.removeEventListener("pointerup", lift);
      window.removeEventListener("pointercancel", leave);
      window.removeEventListener("blur", leave);
      document.documentElement.removeEventListener("pointerleave", leave);
      document.removeEventListener("visibilitychange", visibility);
      delete document.documentElement.dataset.flowGiven;
    };
  }, []);

  return (
    <div className="flow-art" aria-hidden="true">
      <Braces ref={braces} />
      <canvas ref={lineRef} className="flow-river" />
      <canvas ref={ref} className="flow-river" />
    </div>
  );
}

/** The lines without WebGL: the same ones, plain, and nothing running along them. */
function strokeLines(context: CanvasRenderingContext2D, { width }: World, { step, columns, y }: Lines, ink: Ink) {
  const half = context.createLinearGradient(width * 0.2, 0, width, 0);
  half.addColorStop(0, "transparent");
  half.addColorStop(0.2, ink.quick);
  half.addColorStop(0.5, ink.warm);
  half.addColorStop(1, "transparent");
  context.strokeStyle = half;
  lineStyles.forEach((style, lane) => {
    context.lineWidth = style.width;
    context.globalAlpha = style.alpha * ink.strength;
    context.beginPath();
    for (let column = 0; column < columns; column++) context.lineTo((column - 1) * step, y[lane * columns + column]);
    context.stroke();
  });
}

/** What is in the water: the ripples and the bytes. */
function paint(context: CanvasRenderingContext2D, world: World, motes: readonly Mote[], ink: Ink, narrow: boolean) {
  const { width } = world;
  for (const ripple of world.ripples) {
    const left = 1 - ripple.age / 1.7;
    context.strokeStyle = ink.quick;
    context.lineCap = "butt";
    for (let ring = 0; ring < 3; ring++) {
      const radius = ripple.age * 460 - ring * 26;
      if (radius <= 0) continue;
      context.lineWidth = 1.8 - ring * 0.4;
      // In short pieces, each as strong as the river is there. They are also far cheaper than a
      // circle as wide as the page, which is drawn through a mask as large.
      const pieces = Math.ceil(radius / 6) + 12;
      const turn = (Math.PI * 2) / pieces;
      for (let piece = 0; piece < pieces; piece++) {
        const from = piece * turn;
        const fade = fadeAt(world, ripple.x + Math.cos(from) * radius, ripple.y + Math.sin(from) * radius, narrow);
        if (fade === 0) continue;
        context.globalAlpha = left * left * (0.6 - ring * 0.17) * ink.strength * fade;
        context.beginPath();
        context.arc(ripple.x, ripple.y, radius, from, from + turn);
        context.stroke();
      }
    }
  }

  context.textAlign = "center";
  context.textBaseline = "middle";
  context.lineCap = "round";
  // Far ones first and three sizes of type, so the font is set three times and not per glyph.
  for (let layer = 0; layer < 3; layer++) {
    context.font = `500 ${[11, 14, 19][layer]}px "JetBrains Mono Variable", ui-monospace, monospace`;
    for (const mote of motes) {
      if (Math.min(Math.floor(mote.depth * 3), 2) !== layer) continue;
      const x = mote.x + mote.drift.x;
      const y = moteY(world, mote.x, mote) + mote.drift.y;
      const fade = fadeAt(world, x, y, narrow);
      if (fade === 0) continue;
      const stirred = stir(mote.drift);
      const alpha = Math.min(0.42 + 0.22 * layer + stirred * 0.6, 1) * ink.strength * fade;
      context.fillStyle = context.strokeStyle = x > width / 2 || stirred > 0.34 ? ink.warm : ink.glyph;
      // Only a few bytes are close enough to read. The rest are points of light.
      if (!mote.letter && stirred < 0.4) {
        const radius = 0.55 + mote.depth * 1.25;
        // The light around a point.
        context.globalAlpha = alpha * 0.16;
        dot(context, x, y, radius + 2.2);
        context.globalAlpha = alpha;
        dot(context, x, y, radius);
        continue;
      }
      const angle = courseAngle(world, mote.x, mote.lane) + mote.drift.vx * 0.0016;
      const speed = moteSpeed(world, mote);
      if (Math.abs(speed) > 150) {
        const cos = Math.cos(angle);
        const sin = Math.sin(angle);
        const trail = Math.min(Math.abs(speed) * 0.09, 120) * Math.sign(speed);
        context.lineWidth = 1 + layer * 0.5;
        context.globalAlpha = alpha * 0.6;
        context.beginPath();
        context.moveTo(x - cos * 8 * Math.sign(speed), y - sin * 8 * Math.sign(speed));
        context.lineTo(x - cos * trail, y - sin * trail);
        context.stroke();
      }
      context.globalAlpha = alpha;
      context.save();
      context.translate(x, y);
      context.rotate(angle);
      context.fillText(mote.glyph, 0, 0);
      context.restore();
    }
  }
  context.globalAlpha = 1;
}

function dot(context: CanvasRenderingContext2D, x: number, y: number, radius: number) {
  context.beginPath();
  context.arc(x, y, radius, 0, Math.PI * 2);
  context.fill();
}
