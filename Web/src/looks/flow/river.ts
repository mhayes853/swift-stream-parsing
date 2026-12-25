// The river in the hero, as arithmetic: the course it runs, what disturbs it, and how a
// thing floating in it answers. No canvas and no DOM here; `River.tsx` draws what this decides.
//
// Two kinds of thing float. A mote is carried along by the current on a lane of its own and is
// pushed off it by whatever disturbs the water. A buoy (a letter of the headline) is anchored: it is pushed the same way and comes back to where it was set.

export interface Vec {
  x: number;
  y: number;
}

/** A turn of water shed from behind the rock, carried downstream while it dies away. */
export interface Eddy extends Vec {
  /** Which way it turns, and how hard. */
  spin: number;
  age: number;
}

/** A ring spreading from where something was dropped in. */
export interface Ripple extends Vec {
  age: number;
}

export interface World {
  width: number;
  height: number;
  /** Seconds the river has been running. */
  time: number;
  /** Pixels a second at the middle of the stream. Below zero it runs backwards. */
  current: number;
  /** Pixels the middle of the stream has travelled. */
  travelled: number;
  /** How far down the page the reader is, which moves the river's course. */
  bend: number;
  /** The page's scroll velocity, in pixels a second. */
  scroll: number;
  /** The pointer: a rock in the stream. `presence` is how much of it is there, 0 to 1. */
  rock: Vec & { vx: number; vy: number; presence: number };
  eddies: Eddy[];
  ripples: Ripple[];
}

export const REST_CURRENT = 34;
export const ROCK_RADIUS = 132;
export const EDDY_LIFE = 2.2;
export const RIPPLE_LIFE = 1.7;
export const RIPPLE_SPEED = 460;
/** Seconds between one eddy and the next, which turns the other way. */
export const SHED_EVERY = 0.34;
const MAX_CURRENT = 1500;

export function stillWater(width: number, height: number): World {
  return {
    width,
    height,
    time: 0,
    current: REST_CURRENT,
    travelled: 0,
    bend: 0,
    scroll: 0,
    rock: { x: 0, y: 0, vx: 0, vy: 0, presence: 0 },
    eddies: [],
    ripples: []
  };
}

/** How fast the river runs: its own pace, more while bytes are arriving, and the page's scroll
 *  on top, so scrolling up runs it backwards. */
export function currentFor(scroll: number, receiving: boolean): number {
  const pushed = REST_CURRENT * (receiving ? 3.2 : 1) + scroll * 0.42;
  return Math.min(Math.max(pushed, -MAX_CURRENT), MAX_CURRENT);
}

/** The height the river runs at, `x` across the page, on lane `lane`: 0 is the middle of the
 *  stream and ±1 its banks. */
export function courseY(world: Pick<World, "width" | "height" | "time" | "bend">, x: number, lane: number): number {
  const { width, height, time, bend } = world;
  // A fan of filaments either side of the gap between the braces. The extra turn
  // depends on the lane so the strands cross, but every one goes through the gap.
  const u = x / width - 0.5;
  const phase = u * 9 + bend + time * 0.15;
  const middle = 0.5 - 0.13 * Math.sin(u * 7) + u * 0.06 * Math.sin(phase);
  const spread = 0.024 + 0.25 * Math.sin(u * 5) ** 2;
  const twist = Math.sin(phase + lane * 3.2);
  return height * (middle + spread * (lane * 0.86 + twist * 0.48));
}

/** The river's slope there, as an angle: what a mote on it is turned to. */
export function courseAngle(world: Pick<World, "width" | "height" | "time" | "bend">, x: number, lane: number): number {
  return Math.atan2(courseY(world, x + 12, lane) - courseY(world, x - 12, lane), 24);
}

/** The push at a point, in pixels a second squared, from everything disturbing the water. */
export function forceAt(world: World, x: number, y: number): Vec {
  let fx = 0;
  let fy = 0;
  const { rock } = world;
  if (rock.presence > 0) {
    const dx = x - rock.x;
    const dy = y - rock.y;
    const distance = Math.hypot(dx, dy);
    if (distance < ROCK_RADIUS) {
      const near = 1 - distance / ROCK_RADIUS;
      const push = 2300 * near * near * rock.presence;
      // Dead centre has no way out of its own; up is as good as any.
      const nx = distance > 0.01 ? dx / distance : 0;
      const ny = distance > 0.01 ? dy / distance : -1;
      // Around, not only away: the turn that leads downstream on whichever side this is.
      const side = ny < 0 ? 1 : -1;
      fx += nx * push - ny * side * push * 0.55 + rock.vx * near * 2.2 * rock.presence;
      fy += ny * push + nx * side * push * 0.55 + rock.vy * near * 2.2 * rock.presence;
    }
  }
  for (const eddy of world.eddies) {
    const dx = x - eddy.x;
    const dy = y - eddy.y;
    const reach = 46 + eddy.age * 34;
    const squared = (dx * dx + dy * dy) / (reach * reach);
    if (squared > 6) continue;
    const turn = (eddy.spin * Math.exp(-squared) * (1 - eddy.age / EDDY_LIFE)) / reach;
    fx += -dy * turn;
    fy += dx * turn;
  }
  for (const ripple of world.ripples) {
    const dx = x - ripple.x;
    const dy = y - ripple.y;
    const distance = Math.hypot(dx, dy);
    const band = (distance - ripple.age * RIPPLE_SPEED) / 44;
    if (Math.abs(band) > 2.5 || distance < 0.01) continue;
    const push = (2600 * Math.exp(-band * band) * (1 - ripple.age / RIPPLE_LIFE)) / distance;
    fx += dx * push;
    fy += dy * push;
  }
  return { x: fx, y: fy };
}

/** The river `dt` seconds later. `shed` says whether an eddy comes off the rock now. */
export function stepWorld(world: World, dt: number, target: number): World {
  const current = world.current + (target - world.current) * (1 - Math.exp(-dt * 7));
  const time = world.time + dt;
  const { rock } = world;
  const eddies = world.eddies
    .map((eddy) => ({ ...eddy, x: eddy.x + current * dt * 1.1, age: eddy.age + dt }))
    .filter((eddy) => eddy.age < EDDY_LIFE);
  const turn = Math.floor(time / SHED_EVERY);
  if (rock.presence > 0.2 && turn !== Math.floor(world.time / SHED_EVERY)) {
    const side = turn % 2 === 0 ? 1 : -1;
    const strength = 1100 + Math.min(Math.hypot(rock.vx, rock.vy), 1400) * 1.6;
    // Off the lee side, a little above and a little below by turns.
    eddies.push({ x: rock.x + 34 * Math.sign(current || 1), y: rock.y + side * 30, spin: side * strength * rock.presence, age: 0 });
  }
  return {
    ...world,
    time,
    current,
    travelled: world.travelled + current * dt,
    eddies,
    ripples: world.ripples.map((ripple) => ({ ...ripple, age: ripple.age + dt })).filter((ripple) => ripple.age < RIPPLE_LIFE)
  };
}

/** Moves the rock toward the pointer. It follows a little behind, as a thing in water does. */
export function stepRock(rock: World["rock"], pointer: Vec, present: boolean, dt: number): World["rock"] {
  const presence = rock.presence + ((present ? 1 : 0) - rock.presence) * (1 - Math.exp(-dt * (present ? 9 : 4)));
  // Coming back from nowhere it starts where the pointer is, not where it last was.
  if (rock.presence < 0.02) return { ...pointer, vx: 0, vy: 0, presence: present ? Math.max(presence, 0.02) : 0 };
  const follow = 1 - Math.exp(-dt * 16);
  const x = rock.x + (pointer.x - rock.x) * follow;
  const y = rock.y + (pointer.y - rock.y) * follow;
  return { x, y, vx: dt > 0 ? (x - rock.x) / dt : 0, vy: dt > 0 ? (y - rock.y) / dt : 0, presence };
}

/** Off its place by (`x`, `y`), and how fast. */
export interface Drift {
  x: number;
  y: number;
  vx: number;
  vy: number;
}

/** One step of a damped spring under a push. Velocity first, so it cannot run away. */
export function stepDrift(drift: Drift, push: Vec, stiffness: number, damping: number, dt: number): Drift {
  const vx = (drift.vx + (push.x - stiffness * drift.x) * dt) / (1 + damping * dt);
  const vy = (drift.vy + (push.y - stiffness * drift.y) * dt) / (1 + damping * dt);
  return { x: drift.x + vx * dt, y: drift.y + vy * dt, vx, vy };
}

export interface Mote {
  /** Along the river, before it is pushed off its lane. */
  x: number;
  lane: number;
  /** 0 far and slow, 1 near and fast. */
  depth: number;
  glyph: string;
  /** One in a few is drawn as a glyph. */
  letter: boolean;
  /** How far the spray reaches above or below the strands, in fractions of the height. */
  spray: number;
  drift: Drift;
}

/** What JSON is written with, and the bytes it is written as. */
export const GLYPHS = ["{", "}", "[", "]", '"', ":", ",", "0", "1", "2", "4", "7", "8", "9", "7B", "22", "3A", "2C", "5B", "7D", "E2", "9F", "0A"];

/** Past the edges by this much a mote is out of sight, and comes round again. */
export const MARGIN = 60;

/** A fixed pseudo-random number in 0..<1 for a whole number: the same river on every load. */
export function noise(seed: number): number {
  const value = Math.sin(seed * 127.1 + 311.7) * 43758.5453;
  return value - Math.floor(value);
}

export function moteCount(width: number, height: number): number {
  return Math.round(Math.min(Math.max((width * height) / 1800, 100), 420));
}

export function seedMotes(count: number, width: number): Mote[] {
  return Array.from({ length: count }, (_, i) => {
    // The mean of two gathers them toward the middle of the stream.
    const lane = (noise(i * 3 + 1) + noise(i * 3 + 2)) * 1.25 - 1.25;
    return {
      x: noise(i * 7 + 5) * (width + 2 * MARGIN) - MARGIN,
      lane,
      depth: noise(i * 11 + 3),
      glyph: GLYPHS[Math.floor(noise(i * 13 + 9) * GLYPHS.length)],
      letter: noise(i * 17 + 4) < 0.13,
      spray: (noise(i * 19 + 8) - 0.5) * 0.68,
      drift: { x: 0, y: 0, vx: 0, vy: 0 }
    };
  });
}

/** Water is faster in the middle than at the banks, and near things pass faster than far ones. */
export function moteSpeed(world: World, mote: Mote): number {
  return world.current * (0.45 + 0.85 * mote.depth) * (1 - 0.45 * Math.min(Math.abs(mote.lane), 1));
}

/** The spray gathers back in as it passes the gap. */
export function moteY(world: World, x: number, mote: Mote): number {
  const spread = Math.min(1, Math.abs(x / world.width - 0.5) * 6);
  return courseY(world, x, mote.lane) + mote.spray * spread * world.height;
}

/** The mote `dt` seconds later: along its lane by the current, off it by whatever pushes. */
export function stepMote(world: World, mote: Mote, dt: number): Mote {
  let x = mote.x + moteSpeed(world, mote) * dt;
  let drift = mote.drift;
  const span = world.width + 2 * MARGIN;
  if (x > world.width + MARGIN || x < -MARGIN) {
    x = ((((x + MARGIN) % span) + span) % span) - MARGIN;
    drift = { x: 0, y: 0, vx: 0, vy: 0 };
  }
  const push = forceAt(world, x + drift.x, moteY(world, x, mote) + drift.y);
  // The page moving drags the near ones with it more than the far ones.
  push.y -= world.scroll * mote.depth * 0.1;
  return { ...mote, x, drift: stepDrift(drift, push, 13, 4.2, dt) };
}

/** How stirred up it is, 0 to 1: drawn warmer and brighter, so a wake can be seen. */
export function stir(drift: Drift): number {
  return Math.min(Math.hypot(drift.vx, drift.vy) / 260 + Math.hypot(drift.x, drift.y) / 170, 1);
}

/** Where a line of the water runs, bent round whatever is in it. A line has no speed of its own,
 *  so it is moved by the push there rather than sprung by it. */
export function lineY(world: World, x: number, lane: number): number {
  const y = courseY(world, x, lane);
  let shift = 0;
  const { rock } = world;
  if (rock.presence > 0) {
    const dx = (x - rock.x) / 118;
    const dy = y - rock.y;
    const beside = Math.exp(-dx * dx) * Math.exp(-(dy * dy) / 16000);
    shift += Math.tanh(dy / 14) * 54 * beside * rock.presence;
  }
  for (const eddy of world.eddies) {
    const dx = x - eddy.x;
    const dy = y - eddy.y;
    const reach = 46 + eddy.age * 34;
    const squared = (dx * dx + dy * dy) / (reach * reach);
    if (squared < 6) shift += ((eddy.spin / 1100) * 15 * dx * Math.exp(-squared) * (1 - eddy.age / EDDY_LIFE)) / reach;
  }
  for (const ripple of world.ripples) {
    const dx = x - ripple.x;
    const dy = y - ripple.y;
    const distance = Math.hypot(dx, dy);
    const band = (distance - ripple.age * RIPPLE_SPEED) / 44;
    if (Math.abs(band) < 2.5) shift += (dy / (distance + 1)) * 26 * Math.exp(-band * band) * (1 - ripple.age / RIPPLE_LIFE);
  }
  return y + shift;
}

/** An anchored letter `dt` seconds later. `size` is its type size: a big letter swings further
 *  than a small one, in proportion. */
export function stepBuoy(world: World, x: number, y: number, size: number, drift: Drift, dt: number): Drift {
  const push = forceAt(world, x, y);
  const give = Math.min(size, 150) * 0.00115 + 0.012;
  const stiffness = 130;
  return stepDrift(drift, { x: push.x * give * 5, y: push.y * give * 5 }, stiffness, 9, dt);
}

/** At rest where it was set, near enough that nobody could tell. */
export function settled(drift: Drift): boolean {
  return Math.abs(drift.x) + Math.abs(drift.y) < 0.04 && Math.abs(drift.vx) + Math.abs(drift.vy) < 0.4;
}

/** How the drawing is keeping up: the time between frames, averaged, since it last gave anything
 *  up, and how much it has given up. 0 is everything; 1 loses the glass's blur and the canvas's
 *  extra resolution; 2 also loses half of what is drawn. */
export interface Effort {
  average: number;
  frames: number;
  given: 0 | 1 | 2;
}
export const FULL_EFFORT: Effort = { average: 1000 / 60, frames: 0, given: 0 };
/** Frames to watch before judging, and the time between them that is too long. */
const WATCHED = 70;
const TOO_LONG = 27;

/** The same after one more frame, `interval` milliseconds after the last. What is given up stays
 *  given up: taking it back would only lose it again. */
export function watch(effort: Effort, interval: number): Effort {
  // A tab that was hidden, or a page that was still loading, says nothing about drawing.
  if (interval <= 0 || interval > 400) return effort;
  const average = effort.average + (interval - effort.average) * 0.05;
  const frames = effort.frames + 1;
  if (frames >= WATCHED && average > TOO_LONG && effort.given < 2) {
    return { ...FULL_EFFORT, given: (effort.given + 1) as Effort["given"] };
  }
  return { ...effort, average, frames };
}
