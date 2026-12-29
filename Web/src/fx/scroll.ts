// One listener and one frame loop for the whole page; the loop stops when the page is at rest.

export function easeVelocity(previous: number, sample: number, dtMs: number, tau = 140): number {
  if (dtMs <= 0) return previous;
  const eased = previous + (sample - previous) * (1 - Math.exp(-dtMs / tau));
  return Math.abs(eased) < 0.5 ? 0 : eased;
}

type Listener = (signal: { y: number; velocity: number }) => void;
const listeners = new Set<Listener>();
let handle = 0;
let last = { y: 0, time: 0 };
let velocity = 0;

function frame(now: number) {
  const y = window.scrollY;
  const dt = now - last.time;
  if (dt > 0) {
    velocity = easeVelocity(velocity, ((y - last.y) / dt) * 1000, dt);
    last = { y, time: now };
  }
  for (const listener of listeners) listener({ y, velocity });
  handle = velocity === 0 ? 0 : requestAnimationFrame(frame);
}

function wake() {
  if (handle !== 0 || typeof requestAnimationFrame === "undefined") return;
  last = { y: last.y, time: performance.now() };
  handle = requestAnimationFrame(frame);
}

export function onScrollSignal(listener: Listener): () => void {
  if (listeners.size === 0) {
    last = { y: window.scrollY, time: performance.now() };
    window.addEventListener("scroll", wake, { passive: true });
  }
  listeners.add(listener);
  listener({ y: window.scrollY, velocity: 0 });
  return () => {
    listeners.delete(listener);
    if (listeners.size === 0) window.removeEventListener("scroll", wake);
  };
}
