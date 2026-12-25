import { useEffect, useRef, useState } from "react";
import { onScrollSignal } from "../../fx/scroll";
import { onReceived, resendStream, setStreamRate } from "../../fx/stream";
import { prefersReducedMotion } from "../../home/useInView";
import { BAUDS, DEFAULT_BAUD, charactersPerSecond, counter } from "./wire";

/**
 * The line the page comes in over, as a bar along the bottom: how much of the page's text has
 * arrived, the speed it arrives at, and a key to send it again. The speed is the reader's to
 * set; the hero's demo sends at it too.
 */
export function Hud() {
  const [speed, setSpeed] = useState(DEFAULT_BAUD);
  const still = prefersReducedMotion();
  const received = useRef<HTMLElement>(null);
  const level = useRef<HTMLElement>(null);

  useEffect(() => {
    setStreamRate(charactersPerSecond(BAUDS[speed].baud));
    return () => setStreamRate(null);
  }, [speed]);
  // Written straight to the page: both change on every frame while something is moving.
  useEffect(
    () =>
      onReceived((bytes) => {
        if (received.current) received.current.textContent = counter(bytes);
      }),
    []
  );
  useEffect(
    () =>
      onScrollSignal(({ velocity }) => {
        level.current?.style.setProperty("--level", Math.min(Math.abs(velocity) / 2600, 1).toFixed(3));
      }),
    []
  );

  return (
    <aside className="wire-hud" aria-label="Line">
      <span className="wire-hud-open">
        <i aria-hidden="true" />
        line open
      </span>
      {!still && (
        <span className="wire-hud-rx">
          rx <b ref={received}>{counter(0)}</b> B
        </span>
      )}
      <div className="wire-hud-baud" role="group" aria-label="Line speed">
        {BAUDS.map(({ baud, label }, index) => (
          <button key={baud} aria-pressed={index === speed} onClick={() => setSpeed(index)} aria-label={`${baud} baud`}>
            {label}
          </button>
        ))}
        <span aria-hidden="true">baud</span>
      </div>
      {!still && (
        <button className="wire-hud-resend" onClick={resendStream}>
          Resend page
        </button>
      )}
      <span className="wire-hud-scroll" aria-hidden="true">
        scroll
        <i ref={level} />
      </span>
    </aside>
  );
}
