import { useEffect, useRef } from "react";
import { onScrollSignal } from "../../fx/scroll";
import { prefersReducedMotion } from "../../home/useInView";
import { Braces } from "./Braces";
import { isReceiving } from "./current";
import {
  type Drift,
  FULL_EFFORT,
  type Mote,
  type World,
  courseAngle,
  moteY,
  currentFor,
  lineY,
  moteCount,
  moteSpeed,
  noise,
  seedMotes,
  settled,
  stepBuoy,
  stepMote,
  stepRock,
  stepWorld,
  stillWater,
  stir,
  watch
} from "./river";

/** The lines drawn along the water, bank to bank. */
const LANES = Array.from({ length: 51 }, (_, i) => -1.12 + (i * 2.24) / 50);
/** How far apart a line's points are, in pixels: closer on a narrow page, where it turns tighter. */
const stepFor = (width: number) => Math.min(Math.max(width / 100, 4), 12);
/** How often the page is looked over for letters that have come, gone or moved. */
const SURVEY_MS = 450;

interface Ink {
  glint: string;
  glyph: string;
  warm: string;
  quick: string;
  strength: number;
}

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

/** A letter that floats: where it was set, on the page, and how far off that it is. */
interface Buoy {
  element: HTMLElement;
  x: number;
  y: number;
  size: number;
  drift: Drift;
  moved: boolean;
}

/** The letters the water moves when a ripple reaches the heading. */
const FLOATS = ".hero h1 .arrive-ch";

/**
 * The river running through the braces. The pointer is a rock in it, the page's scroll velocity is its
 * current, and a press anywhere drops a ripple. The same water pushes the letters of the
 * heading, which are anchored and come back.
 */
export function River() {
  const ref = useRef<HTMLCanvasElement>(null);

  useEffect(() => {
    const canvas = ref.current;
    const context = canvas && typeof CanvasRenderingContext2D !== "undefined" ? canvas.getContext("2d") : null;
    if (!canvas || !context) return;
    const still = prefersReducedMotion();
    let ink = readInk();
    let world = stillWater(1, 1);
    let visible = typeof IntersectionObserver === "undefined";
    let left = 0;
    let top = 0;
    let motes: Mote[] = [];
    let buoys: Buoy[] = [];
    let surveyed = -SURVEY_MS;
    const pointer = { x: 0, y: 0, present: false };
    let handle = 0;
    let before: number | null = null;
    let effort = FULL_EFFORT;

    const resize = () => {
      const { width, height } = canvas.getBoundingClientRect();
      if (!width || !height) return;
      const ratio = Math.min(window.devicePixelRatio || 1, effort.given > 0 ? 1 : 2);
      // A phone's address bar coming and going changes the height alone; the motes stay.
      if (motes.length === 0 || width !== world.width) motes = seedMotes(moteCount(width, height), width);
      world = { ...world, width, height };
      canvas.width = Math.round(width * ratio);
      canvas.height = Math.round(height * ratio);
      context.setTransform(ratio, 0, 0, ratio, 0, 0);
      surveyed = -SURVEY_MS;
      if (still) paint(context, world, motes, ink);
    };

    const giveUp = () => {
      document.documentElement.dataset.flowGiven = String(effort.given);
      if (effort.given === 2) motes = motes.filter((_, i) => i % 2 === 0);
      resize();
    };

    const survey = () => {
      const known = new Map(buoys.map((buoy) => [buoy.element, buoy]));
      const box = canvas.getBoundingClientRect();
      left = box.left;
      top = box.top + window.scrollY;
      buoys = [...document.querySelectorAll<HTMLElement>(FLOATS)].map((element) => {
        const drift = known.get(element)?.drift ?? { x: 0, y: 0, vx: 0, vy: 0 };
        const box = element.getBoundingClientRect();
        return {
          element,
          x: box.left + box.width / 2 - drift.x - left,
          y: box.top + box.height / 2 - drift.y + window.scrollY - top,
          size: box.height,
          drift,
          moved: known.get(element)?.moved ?? false
        };
      });
    };

    const float = (dt: number) => {
      for (const buoy of buoys) {
        const y = buoy.y;
        if (y < -200 || y > world.height + 200) {
          if (buoy.moved) sink(buoy);
          continue;
        }
        const next = stepBuoy(world, buoy.x + buoy.drift.x, y + buoy.drift.y, buoy.size, buoy.drift, dt);
        if (settled(next)) {
          if (buoy.moved) sink(buoy);
          continue;
        }
        buoy.drift = next;
        buoy.moved = true;
        buoy.element.style.translate = `${next.x.toFixed(2)}px ${next.y.toFixed(2)}px`;
        buoy.element.style.rotate = `${(next.x * 0.32).toFixed(2)}deg`;
      }
    };

    const tick = (now: number) => {
      const dt = before === null ? 0 : Math.min((now - before) / 1000, 1 / 24);
      const { given } = effort;
      if (before !== null) effort = watch(effort, now - before);
      if (effort.given !== given) giveUp();
      before = now;
      if (now - surveyed > SURVEY_MS) {
        surveyed = now;
        survey();
      }
      world = { ...world, rock: stepRock(world.rock, { x: pointer.x - left, y: pointer.y + window.scrollY - top }, pointer.present, dt) };
      world = stepWorld(world, dt, currentFor(world.scroll, isReceiving()));
      motes = motes.map((mote) => stepMote(world, mote, dt));
      float(dt);
      paint(context, world, motes, ink, effort.given === 2 ? 2 : 1);
      handle = requestAnimationFrame(tick);
    };
    const start = () => {
      if (still || !visible || handle !== 0 || document.hidden) return;
      before = null;
      handle = requestAnimationFrame(tick);
    };
    const stop = () => {
      cancelAnimationFrame(handle);
      handle = 0;
      buoys.forEach(sink);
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
      if (event.pointerType === "mouse") move(event);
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

    const recolour = new MutationObserver(() => {
      ink = readInk();
      if (still) paint(context, world, motes, ink);
    });
    recolour.observe(document.documentElement, { attributes: true, attributeFilter: ["data-theme", "data-look"] });
    const quiet = onScrollSignal(({ y, velocity }) => {
      world = { ...world, bend: y * 0.00052, scroll: velocity };
    });
    window.addEventListener("resize", resize);
    if (!still) {
      window.addEventListener("pointermove", move, { passive: true });
      window.addEventListener("pointerdown", drop, { passive: true });
      window.addEventListener("pointerup", lift, { passive: true });
      window.addEventListener("pointercancel", leave, { passive: true });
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
      window.removeEventListener("resize", resize);
      window.removeEventListener("pointermove", move);
      window.removeEventListener("pointerdown", drop);
      window.removeEventListener("pointerup", lift);
      window.removeEventListener("pointercancel", leave);
      document.documentElement.removeEventListener("pointerleave", leave);
      document.removeEventListener("visibilitychange", visibility);
      buoys.forEach(sink);
      delete document.documentElement.dataset.flowGiven;
    };
  }, []);

  return (
    <div className="flow-art" aria-hidden="true">
      <Braces />
      <canvas ref={ref} className="flow-river" aria-hidden="true" />
    </div>
  );
}

/** Puts a letter back exactly where it was set. */
function sink(buoy: Buoy) {
  buoy.drift = { x: 0, y: 0, vx: 0, vy: 0 };
  buoy.moved = false;
  buoy.element.style.translate = "";
  buoy.element.style.rotate = "";
}

function trace(context: CanvasRenderingContext2D, world: World, lane: number) {
  const step = stepFor(world.width);
  for (let x = -step; x <= world.width + step; x += step) context.lineTo(x, lineY(world, x, lane));
}

function paint(context: CanvasRenderingContext2D, world: World, motes: readonly Mote[], ink: Ink, every = 1) {
  const { width, height } = world;
  context.clearRect(0, 0, width, height);
  context.lineCap = "round";
  context.lineJoin = "round";

  // A continuous change of ink across all lanes, so a byte changes colour as it
  // passes the waist. Broad, faint copies of the brightest lines supply the bloom.
  const thread = context.createLinearGradient(0, 0, width, 0);
  thread.addColorStop(0, ink.quick);
  thread.addColorStop(0.39, ink.quick);
  thread.addColorStop(0.5, ink.glint);
  thread.addColorStop(0.61, ink.warm);
  thread.addColorStop(1, ink.warm);
  context.strokeStyle = thread;
  const quick = Math.min(Math.abs(world.current) / 500, 1);
  LANES.forEach((lane, i) => {
    if (i % every !== 0) return;
    const bright = i % 8 === 0;
    const intensity = (1 - 0.55 * Math.abs(lane)) * ink.strength;
    context.beginPath();
    trace(context, world, lane);
    if (bright) {
      context.lineWidth = 11;
      context.globalAlpha = 0.055 * intensity;
      context.stroke();
    }
    context.lineWidth = bright ? 1.5 : 0.75;
    context.globalAlpha = (bright ? 0.7 : 0.12 + noise(i) * 0.34) * intensity;
    context.stroke();
    if (i % 2 !== 0) return;
    context.globalAlpha = (0.7 + 0.3 * quick) * ink.strength;
    context.lineWidth = bright ? 2.2 : 1.3;
    context.setLineDash([3 + noise(i) * 40 + quick * 70, 270 + i * 11]);
    context.lineDashOffset = -(world.travelled * (1.5 + (i % 3) * 0.35) + i * 313);
    context.stroke();
    context.setLineDash([]);
  });

  for (const ripple of world.ripples) {
    const left = 1 - ripple.age / 1.7;
    context.strokeStyle = ink.quick;
    for (let ring = 0; ring < 3; ring++) {
      const radius = ripple.age * 460 - ring * 26;
      if (radius <= 0) continue;
      context.globalAlpha = left * left * (0.6 - ring * 0.17) * ink.strength;
      context.lineWidth = 1.8 - ring * 0.4;
      context.beginPath();
      context.arc(ripple.x, ripple.y, radius, 0, Math.PI * 2);
      context.stroke();
    }
  }

  context.textAlign = "center";
  context.textBaseline = "middle";
  // Far ones first and three sizes of type, so the font is set three times and not per glyph.
  for (let layer = 0; layer < 3; layer++) {
    context.font = `500 ${[11, 14, 19][layer]}px "JetBrains Mono Variable", ui-monospace, monospace`;
    for (const mote of motes) {
      if (Math.min(Math.floor(mote.depth * 3), 2) !== layer) continue;
      const x = mote.x + mote.drift.x;
      const y = moteY(world, mote.x, mote) + mote.drift.y;
      if (y < -30 || y > height + 30) continue;
      const stirred = stir(mote.drift);
      const hot = x > width / 2 || stirred > 0.34;
      const angle = courseAngle(world, mote.x, mote.lane) + mote.drift.vx * 0.0016;
      const speed = moteSpeed(world, mote);
      context.globalAlpha = Math.min(0.42 + 0.22 * layer + stirred * 0.6, 1) * ink.strength;
      context.fillStyle = context.strokeStyle = hot ? ink.warm : ink.glyph;
      const cos = Math.cos(angle);
      const sin = Math.sin(angle);
      // Only a few bytes are close enough to read. The rest are points of light.
      if (!mote.letter && stirred < 0.4) {
        const radius = 0.55 + mote.depth * 1.25;
        context.beginPath();
        context.arc(x, y, radius, 0, Math.PI * 2);
        context.fill();
        continue;
      }
      if (Math.abs(speed) > 150) {
        const trail = Math.min(Math.abs(speed) * 0.09, 120) * Math.sign(speed);
        context.lineWidth = 1 + layer * 0.5;
        context.beginPath();
        context.moveTo(x - cos * 8 * Math.sign(speed), y - sin * 8 * Math.sign(speed));
        context.lineTo(x - cos * trail, y - sin * trail);
        context.globalAlpha *= 0.6;
        context.stroke();
        context.globalAlpha /= 0.6;
      }
      context.save();
      context.translate(x, y);
      context.rotate(angle);
      context.fillText(mote.glyph, 0, 0);
      context.restore();
    }
  }
  context.globalAlpha = 1;
}
