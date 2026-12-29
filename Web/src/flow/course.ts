export interface Vec {
  x: number;
  y: number;
}

export interface Eddy extends Vec {
  spin: number;
  age: number;
}

export interface Ripple extends Vec {
  age: number;
}

export interface World {
  width: number;
  height: number;
  time: number;
  current: number;
  travelled: number;
  bend: number;
  scroll: number;
  rock: Vec & { vx: number; vy: number; presence: number };
  eddies: Eddy[];
  ripples: Ripple[];
}

export const REST_CURRENT = 34;
export const ROCK_RADIUS = 132;
export const EDDY_LIFE = 2.2;
export const RIPPLE_LIFE = 1.7;
export const RIPPLE_SPEED = 460;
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

export function currentFor(scroll: number, receiving: boolean): number {
  const pushed = REST_CURRENT * (receiving ? 3.2 : 1) + scroll * 0.42;
  return Math.min(Math.max(pushed, -MAX_CURRENT), MAX_CURRENT);
}

export function courseY(world: Pick<World, "width" | "height" | "time" | "bend">, x: number, lane: number): number {
  const { width, height, time, bend } = world;
  // Strands cross by lane phase while converging through the gap between the braces.
  const u = x / width - 0.5;
  const phase = u * 9 + bend + time * 0.15;
  const middle = 0.5 - 0.13 * Math.sin(u * 7) + u * 0.06 * Math.sin(phase);
  const spread = 0.024 + 0.25 * Math.sin(u * 5) ** 2;
  const twist = Math.sin(phase + lane * 3.2);
  return height * (middle + spread * (lane * 0.86 + twist * 0.48));
}

export function courseAngle(world: Pick<World, "width" | "height" | "time" | "bend">, x: number, lane: number): number {
  return Math.atan2(courseY(world, x + 12, lane) - courseY(world, x - 12, lane), 24);
}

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

export function stepRock(rock: World["rock"], pointer: Vec, present: boolean, dt: number): World["rock"] {
  const presence = rock.presence + ((present ? 1 : 0) - rock.presence) * (1 - Math.exp(-dt * (present ? 9 : 4)));
  // Coming back from nowhere it starts where the pointer is, not where it last was.
  if (rock.presence < 0.02) return { ...pointer, vx: 0, vy: 0, presence: present ? Math.max(presence, 0.02) : 0 };
  const follow = 1 - Math.exp(-dt * 16);
  const x = rock.x + (pointer.x - rock.x) * follow;
  const y = rock.y + (pointer.y - rock.y) * follow;
  return { x, y, vx: dt > 0 ? (x - rock.x) / dt : 0, vy: dt > 0 ? (y - rock.y) / dt : 0, presence };
}

// The glass square is centred on the wider canvas, so both axes scale by height.
export function bracePose({ width, height, rock }: Pick<World, "width" | "height" | "rock">) {
  const x = (2 * rock.x - width) / height;
  const y = (2 * rock.y - height) / height;
  const radius = Math.hypot(x, y);
  const proximity = Math.max(0, Math.min(1, (1.6 - radius) / 0.8));
  const weight = rock.presence * proximity * proximity * (3 - 2 * proximity);
  return {
    x: x * weight,
    y: y * weight,
    open: weight * Math.exp(-2 * radius * radius),
    light: weight
  };
}

export interface Drift {
  x: number;
  y: number;
  vx: number;
  vy: number;
}

// Semi-implicit Euler (velocity first) keeps the damped spring stable.
export function stepDrift(drift: Drift, push: Vec, stiffness: number, damping: number, dt: number): Drift {
  const vx = (drift.vx + (push.x - stiffness * drift.x) * dt) / (1 + damping * dt);
  const vy = (drift.vy + (push.y - stiffness * drift.y) * dt) / (1 + damping * dt);
  return { x: drift.x + vx * dt, y: drift.y + vy * dt, vx, vy };
}

export interface Mote {
  x: number;
  lane: number;
  depth: number;
  glyph: string;
  letter: boolean;
  spray: number;
  drift: Drift;
}

export const GLYPHS = ["{", "}", "[", "]", '"', ":", ",", "0", "1", "2", "4", "7", "8", "9", "7B", "22", "3A", "2C", "5B", "7D", "E2", "9F", "0A"];

export const MARGIN = 60;

// Deterministic hash in [0, 1) so the river seeds identically on every load.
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

export function moteSpeed(world: World, mote: Mote): number {
  return world.current * (0.45 + 0.85 * mote.depth) * (1 - 0.45 * Math.min(Math.abs(mote.lane), 1));
}

export function moteY(world: World, x: number, mote: Mote): number {
  const spread = Math.min(1, Math.abs(x / world.width - 0.5) * 6);
  return courseY(world, x, mote.lane) + mote.spray * spread * world.height;
}

const SETTLED: Drift = { x: 0, y: 0, vx: 0, vy: 0 };
const isSettled = ({ x, y, vx, vy }: Drift) => Math.abs(x) + Math.abs(y) < 0.05 && Math.abs(vx) + Math.abs(vy) < 0.05;

export function isCalm({ rock, eddies, ripples, scroll }: World): boolean {
  return rock.presence === 0 && eddies.length === 0 && ripples.length === 0 && scroll === 0;
}

export function stepMote(world: World, mote: Mote, dt: number): Mote {
  let x = mote.x + moteSpeed(world, mote) * dt;
  let drift = mote.drift;
  const span = world.width + 2 * MARGIN;
  if (x > world.width + MARGIN || x < -MARGIN) {
    x = ((((x + MARGIN) % span) + span) % span) - MARGIN;
    drift = { x: 0, y: 0, vx: 0, vy: 0 };
  }
  if (isCalm(world) && isSettled(drift)) return { ...mote, x, drift: SETTLED };
  const push = forceAt(world, x + drift.x, moteY(world, x, mote) + drift.y);
  push.y -= world.scroll * mote.depth * 0.1;
  return { ...mote, x, drift: stepDrift(drift, push, 13, 4.2, dt) };
}

export function stir(drift: Drift): number {
  return Math.min(Math.hypot(drift.vx, drift.vy) / 260 + Math.hypot(drift.x, drift.y) / 170, 1);
}

export function lineY(world: World, x: number, lane: number): number {
  const y = courseY(world, x, lane);
  return y + bendAt(world, x, y);
}

function bendAt(world: World, x: number, y: number): number {
  let shift = 0;
  const { rock } = world;
  if (rock.presence > 0) {
    const dx = (x - rock.x) / 118;
    const dy = y - rock.y;
    const beside = Math.exp(-dx * dx - (dy * dy) / 16000);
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
  return shift;
}

function isBent({ rock, eddies, ripples }: World, x: number): boolean {
  if (rock.presence > 0 && Math.abs(x - rock.x) < 118 * 2.6) return true;
  if (eddies.some((eddy) => Math.abs(x - eddy.x) < (46 + eddy.age * 34) * 2.45)) return true;
  return ripples.some((ripple) => Math.abs(x - ripple.x) < ripple.age * RIPPLE_SPEED + 110);
}

export interface Lines {
  step: number;
  columns: number;
  y: Float32Array;
}

// Hoists per-lane and per-column trig via angle-addition so each frame computes hundreds of sines
// instead of ~20k; reuses `into`.
export function drawLines(world: World, lanes: readonly number[], step: number, into?: Lines): Lines {
  const { width, height, time, bend } = world;
  const columns = Math.ceil((width + step) / step) + 2;
  const size = columns * lanes.length;
  const y = into?.y.length === size ? into.y : new Float32Array(size);
  const turns = lanes.map((lane) => ({ sin: Math.sin(lane * 3.2), cos: Math.cos(lane * 3.2) }));
  for (let column = 0; column < columns; column++) {
    const x = (column - 1) * step;
    const u = x / width - 0.5;
    const phase = u * 9 + bend + time * 0.15;
    const sin = Math.sin(phase);
    const cos = Math.cos(phase);
    const middle = 0.5 - 0.13 * Math.sin(u * 7) + u * 0.06 * sin;
    const spread = 0.024 + 0.25 * Math.sin(u * 5) ** 2;
    const bent = isBent(world, x);
    for (let lane = 0; lane < lanes.length; lane++) {
      const twist = sin * turns[lane].cos + cos * turns[lane].sin;
      const at = height * (middle + spread * (lanes[lane] * 0.86 + twist * 0.48));
      y[lane * columns + column] = bent ? at + bendAt(world, x, at) : at;
    }
  }
  return { step, columns, y };
}

// Fade-in x-fractions; on wide screens the water clears the headline copy.
export const bankFade = (narrow: boolean): [number, number] => (narrow ? [0, 0.1] : [0.19, 0.35]);

export function fadeAt({ width, height }: World, x: number, y: number, narrow: boolean): number {
  const [gone, whole] = bankFade(narrow);
  const share = (value: number) => Math.min(Math.max(value, 0), 1);
  const u = x / width;
  const v = y / height;
  return share((u - gone) / (whole - gone)) * share((1 - u) / 0.1) * share(v / 0.13) * share((1 - v) / 0.13);
}

// Quality ladder: 0 = full, 1 = drop backdrop blur & high DPR, 2 = also halve motes.
export interface Effort {
  average: number;
  frames: number;
  given: 0 | 1 | 2;
}
export const FULL_EFFORT: Effort = { average: 1000 / 60, frames: 0, given: 0 };
const WATCHED = 70;
const TOO_LONG = 27;

// Monotonic degradation: stepping back up would only oscillate.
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

// Cap at ~100 Hz; faster displays burn extra frames with no visible difference.
export const SHORTEST_FRAME = 9.5;
