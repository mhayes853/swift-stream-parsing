import { describe, expect, it } from "vitest";
import {
  EDDY_LIFE,
  type Drift,
  type Effort,
  FULL_EFFORT,
  MARGIN,
  type Mote,
  REST_CURRENT,
  RIPPLE_LIFE,
  ROCK_RADIUS,
  SHED_EVERY,
  type World,
  bracePose,
  courseY,
  currentFor,
  drawLines,
  fadeAt,
  forceAt,
  isCalm,
  lineY,
  moteCount,
  moteSpeed,
  seedMotes,
  stepDrift,
  stepMote,
  stepRock,
  stepWorld,
  stillWater,
  stir,
  watch
} from "./course";

const REST: Drift = { x: 0, y: 0, vx: 0, vy: 0 };
const water = (over: Partial<World> = {}): World => ({ ...stillWater(1400, 900), ...over });
const rock = (x: number, y: number) => ({ x, y, vx: 0, vy: 0, presence: 1 });
const mote = (over: Partial<Mote> = {}): Mote => ({ x: 400, lane: 0, depth: 0.5, glyph: "{", letter: false, spray: 0, drift: REST, ...over });

describe("courseY", () => {
  it("keeps every strand inside the gap as the river turns", () => {
    for (const width of [540, 1050]) {
      const height = width / 2;
      for (const time of [0, 5, 15, 30]) {
        for (const lane of [-1.12, -0.5, 0, 0.5, 1.12]) {
          const y = courseY(water({ width, height, time, bend: time / 3 }), width / 2, lane);
          expect(Math.abs(y - height / 2)).toBeLessThan(height * 0.04);
        }
      }
    }
  });
});

describe("currentFor", () => {
  it("runs with the page's scroll, faster while bytes arrive, and backwards on the way up", () => {
    expect(currentFor(0, false)).toBe(REST_CURRENT);
    expect(currentFor(0, true)).toBeGreaterThan(REST_CURRENT);
    expect(currentFor(1200, false)).toBeGreaterThan(currentFor(0, true));
    expect(currentFor(-1200, false)).toBeLessThan(0);
  });

  it("has a top speed both ways", () => {
    expect(currentFor(1e6, true)).toBe(-currentFor(-1e6, false));
  });
});

describe("forceAt", () => {
  it("is nothing in undisturbed water, or out of the rock's reach", () => {
    expect(forceAt(water(), 300, 300)).toEqual({ x: 0, y: 0 });
    expect(forceAt(water({ rock: rock(300, 300) }), 300 + ROCK_RADIUS + 1, 300)).toEqual({ x: 0, y: 0 });
  });

  it("parts around the rock, more the nearer, and downstream on both sides of it", () => {
    const world = water({ rock: rock(300, 300) });
    const above = forceAt(world, 300, 260);
    const below = forceAt(world, 300, 340);
    expect(above.y).toBeLessThan(0);
    expect(below.y).toBeGreaterThan(0);
    expect(above.x).toBeGreaterThan(0);
    expect(below.x).toBeGreaterThan(0);
    expect(Math.abs(forceAt(world, 300, 280).y)).toBeGreaterThan(Math.abs(above.y));
    const centre = forceAt(world, 300, 300);
    expect(Number.isFinite(centre.x) && Number.isFinite(centre.y)).toBe(true);
  });

  it("pushes outward where a ripple's ring is, and nowhere else", () => {
    const world = water({ ripples: [{ x: 500, y: 400, age: 0.5 }] });
    const ring = 230;
    expect(forceAt(world, 500 + ring, 400).x).toBeGreaterThan(0);
    expect(forceAt(world, 500 - ring, 400).x).toBeLessThan(0);
    expect(forceAt(world, 510, 400)).toEqual({ x: 0, y: 0 });
  });

  it("turns the water around an eddy", () => {
    const world = water({ eddies: [{ x: 500, y: 400, spin: 1000, age: 0 }] });
    expect(forceAt(world, 530, 400).y).toBeGreaterThan(0);
    expect(forceAt(world, 470, 400).y).toBeLessThan(0);
    expect(forceAt(world, 500, 430).x).toBeLessThan(0);
  });
});

describe("stepWorld", () => {
  it("eases to the current asked for and counts how far it has run", () => {
    let world = water();
    for (let i = 0; i < 120; i++) world = stepWorld(world, 1 / 60, 500);
    expect(world.current).toBeCloseTo(500, 1);
    expect(world.travelled).toBeGreaterThan(500);
    expect(world.time).toBeCloseTo(2);
  });

  it("sheds eddies off the rock, turning by turns, which drift downstream and die", () => {
    let world = water({ rock: rock(300, 300) });
    for (let i = 0; i < Math.ceil((SHED_EVERY * 3) / 0.02); i++) world = stepWorld(world, 0.02, REST_CURRENT);
    expect(world.eddies.length).toBeGreaterThanOrEqual(2);
    expect(Math.sign(world.eddies[0].spin)).toBe(-Math.sign(world.eddies[1].spin));
    expect(world.eddies[0].x).toBeGreaterThan(world.eddies[1].x);
    world = { ...world, rock: { ...world.rock, presence: 0 } };
    for (let i = 0; i < EDDY_LIFE / 0.02 + 1; i++) world = stepWorld(world, 0.02, REST_CURRENT);
    expect(world.eddies).toEqual([]);
  });

  it("sheds nothing with no rock in it, and forgets a ripple that has spread", () => {
    let world = water({ ripples: [{ x: 1, y: 1, age: 0 }] });
    for (let i = 0; i < RIPPLE_LIFE / 0.02 + 1; i++) world = stepWorld(world, 0.02, REST_CURRENT);
    expect(world.eddies).toEqual([]);
    expect(world.ripples).toEqual([]);
  });
});

describe("stepRock", () => {
  it("appears where the pointer is, follows it, and sinks when it leaves", () => {
    let at = stepRock({ x: 0, y: 0, vx: 0, vy: 0, presence: 0 }, { x: 500, y: 300 }, true, 1 / 60);
    expect(at).toMatchObject({ x: 500, y: 300, vx: 0 });
    at = stepRock(at, { x: 600, y: 300 }, true, 1 / 60);
    expect(at.x).toBeGreaterThan(500);
    expect(at.x).toBeLessThan(600);
    expect(at.vx).toBeGreaterThan(0);
    for (let i = 0; i < 180; i++) at = stepRock(at, { x: 600, y: 300 }, false, 1 / 60);
    expect(at.presence).toBe(0);
  });
});

describe("a mote", () => {
  it("is carried downstream, and upstream when the river runs backwards", () => {
    expect(stepMote(water(), mote(), 0.1).x).toBeGreaterThan(400);
    expect(stepMote(water({ current: -300 }), mote(), 0.1).x).toBeLessThan(400);
  });

  it("runs faster in the middle and near than at the bank and far", () => {
    expect(moteSpeed(water(), mote())).toBeGreaterThan(moteSpeed(water(), mote({ lane: 1 })));
    expect(moteSpeed(water(), mote({ depth: 1 }))).toBeGreaterThan(moteSpeed(water(), mote({ depth: 0 })));
  });

  it("comes round again from the other side, whichever way it left", () => {
    const right = stepMote(water({ current: 400 }), mote({ x: 1400 + MARGIN - 1 }), 0.1);
    expect(right.x).toBeLessThan(0);
    const left = stepMote(water({ current: -400 }), mote({ x: -MARGIN + 1 }), 0.1);
    expect(left.x).toBeGreaterThan(1400);
    expect(left.drift).toEqual(REST);
  });

  it("is pushed off its lane by the rock and closes up behind it", () => {
    const start = mote();
    let world = water({ current: 0 });
    world = { ...world, rock: rock(400, courseY(world, 400, 0) + 30) };
    let floating = start;
    for (let i = 0; i < 60; i++) floating = stepMote(world, floating, 1 / 60);
    expect(floating.drift.y).toBeLessThan(-20);
    expect(stir(floating.drift)).toBeGreaterThan(0.1);
    world = { ...world, rock: { ...world.rock, presence: 0 } };
    for (let i = 0; i < 360; i++) floating = stepMote(world, floating, 1 / 60);
    expect(Math.abs(floating.drift.y)).toBeLessThan(1);
  });

  it("is seeded the same way every time, within the page and mostly mid-stream", () => {
    const motes = seedMotes(200, 1400);
    expect(motes).toEqual(seedMotes(200, 1400));
    for (const { x, lane, glyph } of motes) {
      expect(x).toBeGreaterThanOrEqual(-MARGIN);
      expect(x).toBeLessThanOrEqual(1400 + MARGIN);
      expect(Math.abs(lane)).toBeLessThanOrEqual(1.25);
      expect(glyph).toBeTruthy();
    }
    expect(motes.filter(({ lane }) => Math.abs(lane) < 0.6).length).toBeGreaterThan(100);
  });

  it("has a few hundred like it on a desktop, fewer on a phone, never thousands", () => {
    expect(moteCount(1440, 900)).toBeGreaterThan(moteCount(390, 844));
    expect(moteCount(5000, 3000)).toBeLessThanOrEqual(420);
  });
});

describe("bracePose", () => {
  const pose = (x: number, y: number, presence = 1, height = 500) =>
    bracePose({ width: height * 2, height, rock: { ...rock(x * height, y * height), presence } });

  it("parts at the centre of the glass and tips towards either side", () => {
    expect(pose(1, 0.5)).toEqual({ x: 0, y: 0, open: 1, light: 1 });
    const left = pose(0.75, 0.25);
    const right = pose(1.25, 0.75);
    expect(left.x).toBeLessThan(0);
    expect(left.y).toBeLessThan(0);
    expect(right.x).toBe(-left.x);
    expect(right.y).toBe(-left.y);
    expect(left.open).toBeLessThan(1);
    expect(left.open).toBe(right.open);
    expect(pose(0.75, 0.25, 1, 240)).toEqual(left);
  });

  it("settles when the pointer leaves the art or the window", () => {
    expect(pose(1.2, 0.5, 0.5).x).toBeCloseTo(pose(1.2, 0.5).x / 2);
    for (const at of [pose(1.2, 0.5, 0), pose(2, 0.5)]) {
      expect(at).toEqual({ x: 0, y: 0, open: 0, light: 0 });
    }
  });
});

describe("stepDrift", () => {
  it("cannot run away, however long a frame takes", () => {
    let drift = REST;
    for (let i = 0; i < 400; i++) drift = stepDrift(drift, { x: 5000, y: -5000 }, 130, 9, 1 / 24);
    expect(Math.abs(drift.x)).toBeLessThan(200);
  });
});

describe("lineY", () => {
  it("is the course in undisturbed water and bends away from the rock on either side", () => {
    const calm = water();
    const y = courseY(calm, 600, 0);
    expect(lineY(calm, 600, 0)).toBe(y);
    expect(lineY(water({ rock: rock(600, y + 20) }), 600, 0)).toBeLessThan(y);
    expect(lineY(water({ rock: rock(600, y - 20) }), 600, 0)).toBeGreaterThan(y);
    expect(lineY(water({ rock: rock(100, y) }), 1300, 0)).toBeCloseTo(courseY(calm, 1300, 0), 1);
  });
});

describe("drawLines", () => {
  const lanes = [-1.12, -0.4, 0, 0.37, 1.12];
  const step = 10;

  it("is lineY for every lane at every column, with whatever is in the water", () => {
    const worlds = [
      water({ time: 7, bend: 0.8 }),
      water({ rock: rock(500, 430) }),
      water({ eddies: [{ x: 700, y: 440, spin: 1600, age: 0.7 }], ripples: [{ x: 300, y: 500, age: 0.6 }] })
    ];
    for (const world of worlds) {
      const lines = drawLines(world, lanes, step);
      lanes.forEach((lane, at) => {
        for (let column = 0; column < lines.columns; column++) {
          const y = lines.y[at * lines.columns + column];
          expect(Math.abs(y - lineY(world, (column - 1) * step, lane))).toBeLessThan(0.1);
        }
      });
    }
  });

  it("reaches past both edges of the page, and uses the last frame's memory again", () => {
    const lines = drawLines(water(), lanes, step);
    expect((lines.columns - 2) * step).toBeGreaterThanOrEqual(1400);
    expect(drawLines(water({ time: 1 }), lanes, step, lines).y).toBe(lines.y);
    expect(drawLines(water({ width: 900 }), lanes, step, lines).y).not.toBe(lines.y);
  });
});

describe("fadeAt", () => {
  const world = water();

  it("is nothing at every edge and everything in the middle", () => {
    for (const narrow of [true, false]) {
      expect(fadeAt(world, 700, 430, narrow)).toBe(1);
      for (const [x, y] of [[0, 430], [1400, 430], [700, 0], [700, world.height], [-80, 430], [700, 2000]]) {
        expect(fadeAt(world, x, y, narrow)).toBe(0);
      }
    }
  });

  it("has the water gone before the headline, unless the headline is above it", () => {
    expect(fadeAt(world, 1400 * 0.18, 430, false)).toBe(0);
    expect(fadeAt(world, 1400 * 0.18, 430, true)).toBe(1);
  });
});

describe("isCalm", () => {
  it("is so only with nothing in the water and the page at rest", () => {
    expect(isCalm(water())).toBe(true);
    expect(isCalm(water({ rock: rock(1, 1) }))).toBe(false);
    expect(isCalm(water({ ripples: [{ x: 1, y: 1, age: 0 }] }))).toBe(false);
    expect(isCalm(water({ scroll: 40 }))).toBe(false);
  });
});

describe("watch", () => {
  const run = (effort: Effort, interval: number, frames: number) => {
    for (let i = 0; i < frames; i++) effort = watch(effort, interval);
    return effort;
  };

  it("gives nothing up while frames come in time, or for one that did not", () => {
    expect(run(FULL_EFFORT, 16.7, 2000).given).toBe(0);
    expect(run(watch(run(FULL_EFFORT, 16.7, 300), 200), 16.7, 300).given).toBe(0);
    expect(run(FULL_EFFORT, 5000, 300)).toEqual(FULL_EFFORT);
  });

  it("gives up a little at a time while it is behind, and no more than twice", () => {
    expect(run(FULL_EFFORT, 45, 69).given).toBe(0);
    expect(run(FULL_EFFORT, 45, 70).given).toBe(1);
    expect(run(FULL_EFFORT, 45, 140).given).toBe(2);
    expect(run(FULL_EFFORT, 45, 2000).given).toBe(2);
    expect(run(run(FULL_EFFORT, 45, 70), 16.7, 2000).given).toBe(1);
  });
});
