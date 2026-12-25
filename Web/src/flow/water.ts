import type { Lines, World } from "./course";
import { bankFade, noise } from "./course";

// The lines of the river. Each is a ribbon on the graphics card: a canvas's own strokes are masks
// the size of the page, and fifty of them a frame were the whole cost of the river.

/** The lines drawn along the water, bank to bank. One in eight is bright. */
export const LANES = Array.from({ length: 51 }, (_, i) => -1.12 + (i * 2.24) / 50);
const isBright = (lane: number) => lane % 8 === 0;
/** How far apart a line's points are, in pixels: closer on a narrow page, where it turns tighter. */
export const stepFor = (width: number) => Math.min(Math.max(width / 100, 4), 12);

/** How a line is drawn: how strong, how wide, how far its light reaches, and whether bytes run
 *  along it. */
export const lineStyles = LANES.map((at, lane) => {
  // Less light toward the banks.
  const intensity = 1 - 0.55 * Math.abs(at);
  return isBright(lane)
    ? { alpha: 0.7 * intensity, width: 1.5, reach: 15, runs: true }
    : { alpha: (0.12 + noise(lane) * 0.34) * intensity, width: 0.75, reach: 3, runs: lane % 2 === 0 };
});

/** What is quick in a line: a short stretch of it, again every `period`, that far `along` it. The
 *  stretch grows with the current. */
export function quickOf(lane: number, { current, travelled }: World) {
  const length = 3 + noise(lane) * 40 + Math.min(Math.abs(current) / 500, 1) * 70;
  const period = length + 270 + lane * 11;
  const along = travelled * (1.5 + (lane % 3) * 0.35) + lane * 313;
  return { length, period, along: ((along % period) + period) % period };
}

export interface Ink {
  glint: string;
  glyph: string;
  warm: string;
  quick: string;
  strength: number;
}

/** The three channels of a `#rrggbb` colour, from 0 to 1. */
export function channels(colour: string): [number, number, number] {
  const bits = Number.parseInt(colour.slice(1), 16);
  return [(bits >> 16) / 255, ((bits >> 8) & 255) / 255, (bits & 255) / 255];
}

// An instance is the stretch of a line between two of its points, and reads the point before and
// the one after as well, so that neighbours turn the same way where they meet.
const VERTEX = `#version 300 es
precision highp float;
layout(location = 0) in float before;
layout(location = 1) in float from;
layout(location = 2) in float to;
layout(location = 3) in float after;
uniform vec2 size;
uniform float gap;
uniform int columns;
uniform vec4 styles[${LANES.length}];
uniform vec3 quicks[${LANES.length}];
out vec2 at;
out float across;
flat out vec4 style;
flat out vec3 quick;
void main() {
  int lane = gl_InstanceID / columns;
  int column = gl_InstanceID % columns;
  // One line's last points and the next one's first are not joined.
  if (column > columns - 4) { gl_Position = vec4(2, 2, 2, 1); return; }
  bool end = gl_VertexID > 1;
  float side = gl_VertexID % 2 == 0 ? -1.0 : 1.0;
  vec2 along = normalize(vec2(2.0 * gap, end ? after - from : to - before));
  style = styles[lane];
  quick = quicks[lane];
  across = side * style.z;
  at = vec2(float(end ? column + 1 : column) * gap, end ? to : from) + vec2(-along.y, along.x) * across;
  gl_Position = vec4(at / size * vec2(2, -2) + vec2(-1, 1), 0, 1);
}`;

const FRAGMENT = `#version 300 es
precision highp float;
in vec2 at;
in float across;
flat in vec4 style;
flat in vec3 quick;
uniform vec2 size;
uniform float ratio;
uniform vec2 bank;
uniform vec2 strength;
uniform vec3 cold;
uniform vec3 waist;
uniform vec3 warm;
out vec4 colour;
// How much of a pixel this far from the middle of a line is inside it.
float cover(float width, float away) { return clamp((width * 0.5 - away) * ratio + 0.5, 0.0, 1.0); }
float light(float spread, float away) { return exp(-away * away / (2.0 * spread * spread)); }
void main() {
  float away = abs(across);
  bool bright = style.z > 8.0;
  float left = 1.0 - style.x * cover(style.y, away);
  if (bright) left *= 1.0 - 0.13 * style.x * light(4.5, away);
  if (style.w > 0.0) {
    // The ends of what is quick are round.
    float run = mod(at.x - quick.z, quick.y);
    float past = min(max(run - quick.x, 0.0), quick.y - run);
    if (run <= quick.x) past = 0.0;
    float near = length(vec2(past, away));
    left *= 1.0 - strength.y * cover(bright ? 2.2 : 1.3, near);
    if (bright) left *= 1.0 - 0.2 * strength.y * light(3.5, near);
  }
  // A line changes colour as it passes the waist, and fades out before it reaches a bank.
  float u = at.x / size.x;
  vec3 ink = u < 0.5 ? mix(cold, waist, clamp((u - 0.39) / 0.11, 0.0, 1.0)) : mix(waist, warm, clamp((u - 0.5) / 0.11, 0.0, 1.0));
  vec2 v = vec2(at.y, size.y - at.y) / (size.y * 0.13);
  float fade = clamp((u - bank.x) / (bank.y - bank.x), 0.0, 1.0) * clamp((1.0 - u) / 0.1, 0.0, 1.0)
    * clamp(v.x, 0.0, 1.0) * clamp(v.y, 0.0, 1.0);
  float alpha = (1.0 - left) * strength.x * fade;
  colour = vec4(ink * alpha, alpha);
}`;

export interface Water {
  draw(lines: Lines, world: World, ink: Ink, narrow: boolean): void;
}

/** The lines' own canvas, or null where there is no WebGL to draw them with. */
export function createWater(canvas: HTMLCanvasElement): Water | null {
  const gl = canvas.getContext("webgl2", { antialias: false, depth: false });
  const program = gl?.createProgram();
  if (!gl || !program) return null;
  for (const [type, source] of [[gl.VERTEX_SHADER, VERTEX], [gl.FRAGMENT_SHADER, FRAGMENT]] as const) {
    const shader = gl.createShader(type);
    if (!shader) return null;
    gl.shaderSource(shader, source);
    gl.compileShader(shader);
    gl.attachShader(program, shader);
  }
  gl.linkProgram(program);
  if (!gl.getProgramParameter(program, gl.LINK_STATUS)) return null;
  gl.useProgram(program);

  gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer());
  for (let point = 0; point < 4; point++) {
    gl.enableVertexAttribArray(point);
    gl.vertexAttribPointer(point, 1, gl.FLOAT, false, 4, point * 4);
    gl.vertexAttribDivisor(point, 1);
  }
  gl.enable(gl.BLEND);
  gl.blendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA);

  const uniform = (name: string) => gl.getUniformLocation(program, name);
  const at = {
    size: uniform("size"), gap: uniform("gap"), columns: uniform("columns"), quicks: uniform("quicks"), ratio: uniform("ratio"),
    bank: uniform("bank"), strength: uniform("strength"), cold: uniform("cold"), waist: uniform("waist"), warm: uniform("warm")
  };
  gl.uniform4fv(uniform("styles"), lineStyles.flatMap(({ alpha, width, reach, runs }) => [alpha, width, reach, runs ? 1 : 0]));
  const quicks = new Float32Array(LANES.length * 3);

  return {
    draw(lines, world, ink, narrow) {
      const { width, height } = world;
      gl.viewport(0, 0, canvas.width, canvas.height);
      gl.clear(gl.COLOR_BUFFER_BIT);
      LANES.forEach((_, lane) => {
        const { length, period, along } = quickOf(lane, world);
        quicks.set([length, period, along], lane * 3);
      });
      gl.uniform3fv(at.quicks, quicks);
      gl.uniform2f(at.size, width, height);
      gl.uniform1f(at.gap, lines.step);
      gl.uniform1i(at.columns, lines.columns);
      gl.uniform1f(at.ratio, canvas.width / width);
      gl.uniform2f(at.bank, ...bankFade(narrow));
      gl.uniform2f(at.strength, ink.strength, 0.7 + 0.3 * Math.min(Math.abs(world.current) / 500, 1));
      gl.uniform3f(at.cold, ...channels(ink.quick));
      gl.uniform3f(at.waist, ...channels(ink.glint));
      gl.uniform3f(at.warm, ...channels(ink.warm));
      gl.bufferData(gl.ARRAY_BUFFER, lines.y, gl.DYNAMIC_DRAW);
      gl.drawArraysInstanced(gl.TRIANGLE_STRIP, 0, 4, lines.y.length - 3);
    }
  };
}
