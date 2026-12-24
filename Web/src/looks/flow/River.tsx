import { useEffect, useRef } from "react";
import { onScrollSignal } from "../../fx/scroll";
import { prefersReducedMotion } from "../../home/useInView";
import { isReceiving } from "./current";
import {
  type Drift,
  FULL_EFFORT,
  type Mote,
  type World,
  courseAngle,
  courseY,
  currentFor,
  lineY,
  moteCount,
  moteSpeed,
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
const LANES = Array.from({ length: 27 }, (_, i) => -1.12 + (i * 2.24) / 26);
/** How far apart a line's points are, in pixels: closer on a narrow page, where it turns tighter. */
const stepFor = (width: number) => Math.min(Math.max(width / 64, 8), 24);
/** How often the page is looked over for letters that have come, gone or moved. */
const SURVEY_MS = 450;

interface Ink {
  line: string;
  water: string;
  glyph: string;
  warm: string;
  quick: string;
  strength: number;
}

function readInk(): Ink {
  const style = getComputedStyle(document.documentElement);
  const read = (name: string) => style.getPropertyValue(name).trim();
  return {
    line: read("--flow-line"),
    water: read("--flow-water"),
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

/** The letters the water moves: the headings', and the demo's document. */
const FLOATS = ".hero h1 .arrive-ch, .section-head h2 .arrive-ch, .flow-ch.in";

/**
 * The river the page floats on. The pointer is a rock in it, the page's scroll velocity is its
 * current, and a press anywhere drops a ripple. The same water pushes the letters of the
 * headings and of the demo's document, which are anchored and come back.
 */
export function River() {
  const ref = useRef<HTMLCanvasElement>(null);

  useEffect(() => {
    const canvas = ref.current;
    const context = canvas && typeof CanvasRenderingContext2D !== "undefined" ? canvas.getContext("2d") : null;
    if (!canvas || !context) return;
    const still = prefersReducedMotion();
    let ink = readInk();
    let world = stillWater(window.innerWidth, window.innerHeight);
    let motes: Mote[] = [];
    let buoys: Buoy[] = [];
    let surveyed = -SURVEY_MS;
    const pointer = { x: 0, y: 0, present: false };
    let handle = 0;
    let before: number | null = null;
    let effort = FULL_EFFORT;

    const resize = () => {
      const width = window.innerWidth;
      const height = window.innerHeight;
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
      const top = window.scrollY;
      buoys = [...document.querySelectorAll<HTMLElement>(FLOATS)].map((element) => {
        const drift = known.get(element)?.drift ?? { x: 0, y: 0, vx: 0, vy: 0 };
        const box = element.getBoundingClientRect();
        return {
          element,
          x: box.left + box.width / 2 - drift.x,
          y: box.top + box.height / 2 - drift.y + top,
          size: box.height,
          drift,
          moved: known.get(element)?.moved ?? false
        };
      });
    };

    const float = (dt: number) => {
      const top = window.scrollY;
      for (const buoy of buoys) {
        const y = buoy.y - top;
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
      world = { ...world, rock: stepRock(world.rock, pointer, pointer.present, dt) };
      world = stepWorld(world, dt, currentFor(world.scroll, isReceiving()));
      motes = motes.map((mote) => stepMote(world, mote, dt));
      float(dt);
      paint(context, world, motes, ink, effort.given === 2 ? 2 : 1);
      handle = requestAnimationFrame(tick);
    };
    const start = () => {
      if (still || handle !== 0 || document.hidden) return;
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
      if (event.pointerType === "mouse") move(event);
      world = { ...world, ripples: [...world.ripples.slice(-5), { x: event.clientX, y: event.clientY, age: 0 }] };
    };
    const visibility = () => (document.hidden ? stop() : start());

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

  return <canvas ref={ref} className="flow-river" aria-hidden="true" />;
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
  const step = stepFor(width);
  context.clearRect(0, 0, width, height);
  context.lineCap = "round";
  context.lineJoin = "round";

  // The body of the water, in three sheets that overlap toward the middle.
  context.fillStyle = ink.water;
  for (const [near, far] of [[-1.12, 0.35], [-0.62, 0.72], [-0.18, 1.12]]) {
    context.beginPath();
    trace(context, world, near);
    for (let x = width + step; x >= -step; x -= step) context.lineTo(x, courseY(world, x, far));
    context.closePath();
    context.fill();
  }

  context.strokeStyle = ink.line;
  LANES.forEach((lane, i) => {
    if (i % every !== 0) return;
    context.globalAlpha = (0.35 + 0.65 * Math.abs(Math.sin(i * 1.9 + 0.6))) * (1 - 0.45 * Math.abs(lane)) * ink.strength;
    context.lineWidth = i % 5 === 0 ? 1.6 : 1;
    context.beginPath();
    trace(context, world, lane);
    context.stroke();
  });

  // Runs of bytes on some of the lines, as far apart as the current is quick.
  const quick = Math.min(Math.abs(world.current) / 500, 1);
  const run = 36 + quick * 260;
  for (let i = 1; i < LANES.length; i += 4) {
    context.strokeStyle = i % 8 === 1 ? ink.warm : ink.quick;
    context.globalAlpha = (0.42 + 0.4 * quick) * ink.strength;
    context.lineWidth = 2;
    context.setLineDash([run, 880 + i * 37]);
    context.lineDashOffset = -(world.travelled * (1.5 + (i % 3) * 0.35) + i * 313);
    context.beginPath();
    trace(context, world, LANES[i]);
    context.stroke();
  }
  context.setLineDash([]);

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
      const y = courseY(world, mote.x, mote.lane) + mote.drift.y;
      if (y < -30 || y > height + 30) continue;
      const stirred = stir(mote.drift);
      const hot = mote.warm || stirred > 0.34;
      const angle = courseAngle(world, mote.x, mote.lane) + mote.drift.vx * 0.0016;
      const speed = moteSpeed(world, mote);
      context.globalAlpha = Math.min(0.18 + 0.14 * layer + stirred * 0.6, 1) * ink.strength;
      context.fillStyle = context.strokeStyle = hot ? ink.warm : ink.glyph;
      const cos = Math.cos(angle);
      const sin = Math.sin(angle);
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
