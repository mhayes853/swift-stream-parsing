import { useLayoutEffect, useMemo, useRef, useState } from "react";
import type { CSSProperties, KeyboardEvent } from "react";
import { prefersReducedMotion } from "../home/useInView";
import { cx } from "../lib/cx";
import { Output, ParserPanel } from "./Panels";
import { BackIcon, ForwardIcon, NextIcon, PauseIcon, PlayIcon, PreviousIcon } from "./icons";
import { Swap } from "./Swap";
import { Tape } from "./Tape";
import { isCall, panelState, plainNote, splitCalls, stepTitle } from "./lib/describe";
import { followTo } from "./lib/follow";
import { glyph, hex, utf8Glyphs } from "./lib/format";
import { usePlayer } from "./lib/player";
import type { SceneContext, SceneFrame } from "./lib/scene";
import type { Direction } from "./lib/swap";
import { direction, swapMs } from "./lib/swap";
import type { Start } from "./lib/timeline";
import { beats, chunkSegments, locate, locateStart, nextStep, previousStep, startFrom, stepAtOffset } from "./lib/timeline";
import { Stack, StatePill, StepNote } from "./parts";
import { framesOf, moduleFor } from "./scenes";
import type { Scene, Step, WalkthroughTrace } from "./types";
import "./walkthrough.css";

/** The home page's centrepiece: one document, fed to the parser a chunk at a time. */
export function Walkthrough({ trace, failure }: { trace: WalkthroughTrace | null; failure: string | null }) {
  if (failure !== null) {
    return (
      <div className="walkthrough">
        <p role="alert">The walkthrough could not be loaded: {failure}</p>
      </div>
    );
  }
  if (trace === null) return <div className="walkthrough loading" aria-busy="true" />;
  return <WalkthroughPlayer trace={trace} start={startFrom(window.location.search)} />;
}

/** Playback rates on offer. */
const SPEEDS = [1, 2, 4];

const frameCount = (trace: WalkthroughTrace) => (scene: Scene, step: Step) => framesOf(scene, { trace, step }).length;

export function WalkthroughPlayer({ trace, start = null }: { trace: WalkthroughTrace; start?: Start | null }) {
  // Two lists over the same trace: a beat per scene, or a beat per frame of every scene.
  const [detail, setDetail] = useState(start?.frame !== undefined);
  const lists = useMemo(
    () => ({ overview: beats(trace, frameCount(trace), false), detail: beats(trace, frameCount(trace), true) }),
    [trace]
  );
  const list = detail ? lists.detail : lists.overview;
  const [initial] = useState(() => (start ? locateStart(list, start) : 0));
  const [speed, setSpeed] = useState(1);
  const beatMs = (detail ? 1000 : 1500) / speed;
  const player = usePlayer(list.length, beatMs, initial);
  const beat = list[player.index];
  // Which way the last move went, so what leaves the stage goes that way and what arrives follows.
  const [moved, setMoved] = useState<{ index: number; way: Direction }>({ index: player.index, way: 1 });
  if (moved.index !== player.index) setMoved({ index: player.index, way: direction(moved.index, player.index, moved.way) });
  const swap = { direction: moved.way, ms: swapMs(beatMs) };
  const step = trace.steps[beat.step];
  const scene = beat.scene >= 0 ? step.scenes[beat.scene] : undefined;
  const context: SceneContext = { trace, step };
  const current: SceneFrame = scene ? framesOf(scene, context)[beat.frame] : { ...plainNote(step), marks: [] };
  // The step's effects are shown on its last beat.
  const shown = panelState(trace, step, list[player.index + 1]?.step !== beat.step);
  const segments = useMemo(() => chunkSegments(trace, list), [trace, list]);

  const setMode = (next: boolean) => {
    if (next === detail) return;
    setDetail(next);
    player.seek(locate(next ? lists.detail : lists.overview, beat));
  };
  const seekStep = (index: number, sceneIndex = 0) =>
    player.seek(locate(list, { step: index, scene: trace.steps[index].scenes.length === 0 ? -1 : sceneIndex }));

  // Stepped through, a drawing too tall for the stage follows the row in hand. Drawn finished, it
  // is read from the top.
  const stage = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    const drawing = stage.current?.querySelector(".wt-swap-item:not(.out) > .vec-stack");
    if (!detail || !drawing || drawing.scrollHeight <= drawing.clientHeight) return;
    const rows = [...drawing.querySelectorAll(".now")].map((row) => row.getBoundingClientRect());
    if (rows.length === 0) return;
    const { scrollTop: at, clientHeight: height, scrollHeight: content } = drawing;
    const origin = drawing.getBoundingClientRect().top - at;
    const top = Math.min(...rows.map((row) => row.top)) - origin;
    const bottom = Math.max(...rows.map((row) => row.bottom)) - origin;
    drawing.scrollTo({ top: followTo({ at, height, content }, top, bottom), behavior: prefersReducedMotion() ? "instant" : "smooth" });
  }, [detail, player.index]);

  const keys = (event: KeyboardEvent) => {
    if (event.target instanceof HTMLInputElement) return;
    if (event.key === "ArrowRight") player.seek(player.index + 1);
    else if (event.key === "ArrowLeft") player.seek(player.index - 1);
    else return;
    event.preventDefault();
  };

  const first = player.index === 0;
  const last = player.index === list.length - 1;
  const View = scene ? moduleFor(scene).View : undefined;
  return (
    <section
      className="walkthrough"
      aria-label="Parser walkthrough"
      onKeyDown={keys}
      style={{ "--wt-swap": `${swap.ms}ms` } as CSSProperties}
    >
      <div className="wt-controls">
        <button
          className={cx("wt-play", player.playing && "playing")}
          onClick={player.toggle}
          aria-label={player.playing ? "Pause" : "Play"}
        >
          {player.playing ? <PauseIcon /> : <PlayIcon />}
          {player.playing ? "Pause" : "Play"}
        </button>
        <div className="wt-group" role="group" aria-label="Step">
          <span className="wt-label" aria-hidden="true">Step</span>
          <button className="wt-move" onClick={() => player.seek(player.index - 1)} aria-label="Previous step" title="Previous step (←)" aria-disabled={first}>
            <BackIcon />
          </button>
          <button className="wt-move" onClick={() => player.seek(player.index + 1)} aria-label="Next step" title="Next step (→)" aria-disabled={last}>
            <ForwardIcon />
          </button>
        </div>
        <div className="wt-group" role="group" aria-label="Token">
          <span className="wt-label" aria-hidden="true">Token</span>
          <button className="wt-move" onClick={() => player.seek(previousStep(list, player.index))} aria-label="Previous token" title="Previous token" aria-disabled={first}>
            <PreviousIcon />
          </button>
          <button className="wt-move" onClick={() => player.seek(nextStep(list, player.index))} aria-label="Next token" title="Next token" aria-disabled={last}>
            <NextIcon />
          </button>
        </div>
        <div className="wt-group" role="group" aria-label="Detail">
          <span className="wt-label" aria-hidden="true">Detail</span>
          <div className="wt-switch">
            <button aria-pressed={!detail} onClick={() => setMode(false)}>
              Tokens
            </button>
            <button aria-pressed={detail} onClick={() => setMode(true)}>
              Instructions
            </button>
          </div>
        </div>
        <div className="wt-group" role="group" aria-label="Speed">
          <span className="wt-label" aria-hidden="true">Speed</span>
          <div className="wt-switch">
            {SPEEDS.map((each) => (
              <button key={each} aria-pressed={each === speed} onClick={() => setSpeed(each)} aria-label={`${each} times speed`}>
                {each}×
              </button>
            ))}
          </div>
        </div>
      </div>

      <div className="wt-scrub" style={{ "--wt-at": `${(100 * player.index) / Math.max(list.length - 1, 1)}%` } as CSSProperties}>
        <div className="wt-scrub-head">
          <span>{step.chunk < trace.chunks.length ? `Chunk ${step.chunk + 1} of ${trace.chunks.length}` : `All ${trace.chunks.length} chunks in`}</span>
          <span className="wt-position">
            Step <b>{`${player.index + 1} / ${list.length}`}</b>
          </span>
        </div>
        <div className="wt-chunks" aria-hidden="true">
          {segments.map((segment) => (
            <button
              key={segment.chunk}
              tabIndex={-1}
              className={cx("wt-chunk", segment.chunk === step.chunk && "on", segment.chunk < step.chunk && "past")}
              style={{ flexGrow: segment.to - segment.from }}
              onClick={() => player.seek(segment.from)}
              title={segment.chunk < trace.chunks.length ? `parse() call ${segment.chunk + 1}` : "finish()"}
            >
              {segment.chunk < trace.chunks.length ? segment.chunk + 1 : "end"}
            </button>
          ))}
        </div>
        <input
          type="range"
          min={0}
          max={list.length - 1}
          value={player.index}
          onChange={(event) => player.seek(Number(event.target.value))}
          aria-label="Position in the parse"
          aria-valuetext={stepTitle(step, trace.chunks.length)}
        />
      </div>

      <Tape
        trace={trace}
        step={step}
        marks={current.marks}
        onSeek={(offset) => {
          const target = stepAtOffset(trace, offset);
          if (target !== undefined) seekStep(target);
        }}
      />

      <Output trace={trace} step={step} shown={shown} />

      <div className="wt-body">
        <div ref={stage} className="wt-stage">
          {/* Three slots, each replaced only when what it holds is: the title with the step, the
              note with the beat, the drawing with the scene. */}
          <Swap id={`${step.index}`} {...swap}>
            <header className="wt-stage-head">
              <h2>
                {splitCalls(stepTitle(step, trace.chunks.length)).map((part) => (isCall(part) ? <code key={part}>{part}</code> : part))}
              </h2>
              {step.scenes.length > 1 && (
                <div className="wt-scene-tabs" role="group" aria-label="Kernels that ran">
                  {step.scenes.map((each, i) => (
                    <button key={i} aria-pressed={i === beat.scene} onClick={() => seekStep(step.index, i)}>
                      {moduleFor(each).title(each)}
                    </button>
                  ))}
                </div>
              )}
            </header>
          </Swap>
          <Swap id={`${step.index}-${beat.scene}-${beat.frame}`} className="wt-swap-note" live {...swap}>
            <StepNote op={current.op}>{current.note}</StepNote>
          </Swap>
          {/* A scene is one drawing from its first frame to its last, and never inherits the
              animation state of the one before. */}
          <Swap id={`${step.index}-${beat.scene}`} className="wt-swap-drawing" {...swap}>
            {scene && View ? (
              <View scene={scene} frame={beat.frame} context={context} />
            ) : step.kind === "finish" ? (
              <Finished trace={trace} />
            ) : (
              <PlainStep trace={trace} step={step} />
            )}
            {scene && beat.frames > 1 && (
              <div className="wt-frames-dots" aria-label={`frame ${beat.frame + 1} of ${beat.frames}`}>
                {Array.from({ length: beat.frames }, (_, i) => (
                  <i key={i} className={cx(i <= beat.frame && "on")} />
                ))}
                {!detail && (
                  <button className="wt-step-in" onClick={() => setMode(true)}>
                    Step through {beat.frames} instructions
                  </button>
                )}
              </div>
            )}
          </Swap>
        </div>
        <aside className="wt-side">
          <ParserPanel trace={trace} shown={shown} />
        </aside>
      </div>

      <p className="wt-provenance">
        Recorded from the shipped parser reading this document in {trace.chunks.length} chunks. Generating the site
        fails unless every step agrees with what the parser did.
      </p>
    </section>
  );
}

/** The last beat: the value the parse ended on, as the recording printed it. */
function Finished({ trace }: { trace: WalkthroughTrace }) {
  return (
    <div className="wt-finish" role="status">
      <strong>
        <span aria-hidden="true">✓</span> Parse complete · {trace.bytes.length} bytes in {trace.chunks.length} chunks
      </strong>
      <pre>{trace.result}</pre>
    </div>
  );
}

/** A step that ran no kernel: the bytes it consumed and the state it left. */
function PlainStep({ trace, step }: { trace: WalkthroughTrace; step: Step }) {
  const bytes = trace.bytes.slice(step.offset, step.offset + step.length);
  const text = utf8Glyphs(bytes).every((g) => g !== "·") ? bytes.map(glyph).join("") : bytes.map(hex).join(" ");
  return (
    <Stack label="State change">
      <div className="wt-transition">
        {bytes.length > 0 && <span className="wt-bigbyte">{text}</span>}
        <StatePill state={step.stateBefore} />
        <span className="wt-arrow" aria-hidden="true">
          →
        </span>
        <StatePill state={step.stateAfter} phase="now" />
      </div>
    </Stack>
  );
}
