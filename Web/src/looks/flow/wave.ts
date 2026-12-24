// The divider's line: a stretch of the river's surface, higher the faster the page moves.

/** The wave's height in pixels at a scroll velocity in pixels a second. */
export function swell(velocity: number): number {
  return 9 + Math.min(Math.abs(velocity) / 55, 30);
}

/** A smooth path across `width`, `periods` waves long, about the height `middle`. `phase` is in
 *  waves. */
export function wavePath(width: number, middle: number, height: number, periods: number, phase: number): string {
  const steps = periods * 4;
  const at = (i: number) => {
    const angle = (i / 4 + phase) * Math.PI * 2;
    return { x: (i / steps) * width, y: middle + Math.sin(angle) * height, slope: Math.cos(angle) * height * Math.PI * 2 * (periods / width) };
  };
  const third = width / steps / 3;
  let path = "";
  for (let i = 0; i <= steps; i++) {
    const point = at(i);
    if (i === 0) {
      path = `M${point.x.toFixed(1)} ${point.y.toFixed(1)}`;
      continue;
    }
    // Hermite to Bézier: the handles lie along the slope at each end.
    const last = at(i - 1);
    path += `C${(last.x + third).toFixed(1)} ${(last.y + last.slope * third).toFixed(1)} ${(point.x - third).toFixed(1)} ${(point.y - point.slope * third).toFixed(1)} ${point.x.toFixed(1)} ${point.y.toFixed(1)}`;
  }
  return path;
}

/** How far along the line its name has been carried, 0 to 1, as the divider goes from the bottom
 *  of the window to the top. */
export function carried(top: number, windowHeight: number): number {
  return Math.min(Math.max(1 - top / windowHeight, 0), 1);
}

/** The name as the bytes that spell it. */
export function spelled(label: string): string {
  return [...new TextEncoder().encode(label)].map((byte) => byte.toString(16).toUpperCase().padStart(2, "0")).join(" ");
}
