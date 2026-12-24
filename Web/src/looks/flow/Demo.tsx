import { memo, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import type { CSSProperties } from "react";
import { cutAt, demoValue, frameAt } from "../../home/demo";
import { cx } from "../../lib/cx";
import { valueRows } from "../../walkthrough/lib/describe";
import type { WalkthroughTrace } from "../../walkthrough/types";
import { setReceiving } from "./current";
import "./demo.css";
import { type Cell, type Link, type PacketState, type Tone, beamPath, firedLink, HOLD_MS, links, nextBoundary, packetState, packets, tones, valueParts } from "./pour";
import { usePour } from "./usePour";

/** How long a change's line stays after the change has landed, in milliseconds. */
const BEAM_FADE_MS = 420;

/** A change on its way from the bytes that spelled it to the field it fills. */
interface Beam {
  step: number;
  path: string;
  /** What the change added, as its field prints it, and the member's kind for its colour. */
  text: string;
  kind: string;
}

/**
 * The recording's document, a chunk at a time. A chunk comes in as one packet and is read from
 * left to right; where the value changes, the reading stops and the change travels to the field
 * it fills. The value beside it is the one the parser held once those bytes were in. It runs by
 * itself until the reader sends a chunk; from then on a press is a chunk.
 */
export function FlowDemo({ trace }: { trace: WalkthroughTrace }) {
  const { ref, arrived, entering, moving, running, still, send, goTo, play, replay } = usePour<HTMLDivElement>(trace);
  const total = trace.bytes.length;
  const frame = frameAt(trace, arrived);
  const done = arrived >= total;
  const rows = useMemo(() => packets(trace), [trace]);
  const tone = useMemo(() => tones(trace), [trace]);
  const changes = useMemo(() => links(trace), [trace]);
  const fired = firedLink(changes, arrived);
  const kinds = useMemo(() => new Map(trace.model.members.map((member) => [member.path, member.kind])), [trace]);
  const beams = useBeams(ref, fired, arrived, still, kinds);

  // The river runs faster while bytes are arriving.
  useEffect(() => {
    setReceiving(moving);
    return () => setReceiving(false);
  }, [moving]);

  const reading = entering ?? frame.chunk;
  const cut = cutAt(trace, arrived);
  const status = done
    ? "complete"
    : moving
      ? `reading chunk ${reading + 1}`
      : arrived === 0
        ? "waiting for bytes"
        : `chunk ${frame.chunk + 1} read${cut ? `, inside ${cut}` : ""}`;
  const due = done ? trace.chunks[0].length : nextBoundary(trace, arrived) - arrived;

  return (
    <div ref={ref} className={cx("flow-demo", moving && "moving", done && "done")} style={{ "--flow-hold": `${HOLD_MS}ms`, "--flow-fade": `${BEAM_FADE_MS}ms` } as CSSProperties}>
      <section className="flow-stream" aria-label="Bytes on the wire">
        <header>
          <span className="flow-status" role="status">
            <i aria-hidden="true" />
            {status}
          </span>
          <span className="flow-count">
            {arrived} / {total} B
          </span>
        </header>
        <ol className="flow-packets">
          {trace.chunks.map(({ index, offset, length }) => {
            const state = packetState(trace, index, arrived, entering);
            const lit = fired && fired.chunk === index && state !== "await" ? fired : null;
            return (
              <li key={index}>
                <Packet
                  index={index}
                  length={length}
                  cells={rows[index]}
                  tone={tone}
                  state={state}
                  read={Math.min(Math.max(arrived - offset, 0), length) + offset}
                  head={state === "now" && moving && arrived > offset}
                  litFrom={lit ? lit.offset : -1}
                  litTo={lit ? lit.end : -1}
                  onGo={goTo}
                  end={offset + length}
                />
              </li>
            );
          })}
        </ol>
        <div className="flow-controls">
          <button className="cta primary flow-send" onClick={send}>
            {done ? "Start again" : "Send next chunk"}
            <span className="flow-due">{due} B</span>
          </button>
          {!still && (
            <button className="flow-run" onClick={done ? replay : play} disabled={running || (moving && !done)}>
              {done ? "Replay" : "Let it run"}
            </button>
          )}
        </div>
      </section>
      <Value trace={trace} arrived={arrived} fired={fired} carried={beams.carried} />
      <svg className="flow-beams" aria-hidden="true">
        {beams.list.map((beam) => (
          <g key={beam.step}>
            <path className="flow-beam-track" d={beam.path} pathLength={1} />
            <path className="flow-beam" d={beam.path} pathLength={1} />
          </g>
        ))}
      </svg>
      {/* What the change added, carried along the same line. */}
      {beams.list.map((beam) => (
        <span key={beam.step} className={cx("flow-carry", `k-${beam.kind}`)} style={{ offsetPath: `path("${beam.path}")` }} aria-hidden="true">
          {beam.text}
        </span>
      ))}
    </div>
  );
}

/**
 * The changes in flight. One starts when the reading passes the end of a step that changed the
 * value: from the last of the bytes that step consumed to the place in the field where what it
 * added is printed. Nothing flies when the count jumps, runs back, or nothing may move.
 */
function useBeams(root: React.RefObject<HTMLElement | null>, fired: Link | null, arrived: number, still: boolean, kinds: Map<string, string>) {
  const [list, setList] = useState<Beam[]>([]);
  // The last step a change set off for, kept after it lands so its mark does not start over.
  const [carried, setCarried] = useState(-1);
  const before = useRef({ step: fired?.step ?? -1, arrived });
  const timers = useRef(new Set<number>());
  useEffect(() => {
    const all = timers.current;
    return () => all.forEach((timer) => window.clearTimeout(timer));
  }, []);
  useLayoutEffect(() => {
    const was = before.current;
    before.current = { step: fired?.step ?? -1, arrived };
    const element = root.current;
    if (!fired || !element || still || fired.step === was.step) return;
    // Only a change the reading has just reached: its end lies in the bytes this frame added.
    if (arrived < was.arrived || fired.end <= was.arrived || arrived - was.arrived > 12) return setList([]);
    const frame = element.getBoundingClientRect();
    const stream = element.querySelector(".flow-stream")?.getBoundingClientRect();
    const value = element.querySelector(".flow-value")?.getBoundingClientRect();
    const source = [...element.querySelectorAll<HTMLElement>(".flow-cell-b")].find((cell) => Number(cell.dataset.at) >= fired.offset);
    const target = element.querySelector<HTMLElement>(`[data-path="${fired.changes[0].path}"] .flow-fresh`);
    if (!source || !target || !stream || !value || frame.width === 0) return;
    const from = source.getBoundingClientRect();
    const to = target.getClientRects()[0] ?? target.getBoundingClientRect();
    // Where the value sits under the stream the change leaves downwards, and across otherwise.
    const below = value.top >= stream.bottom - 1;
    // Along the foot of the text at both ends, so the line underlines what it passes and what
    // it carries rides on it.
    const path = beamPath({ x: from.left - frame.left, y: from.bottom - frame.top }, { x: to.left - frame.left, y: to.bottom - frame.top }, below);
    const text = target.textContent ?? "";
    setList((all) => [...all.filter((beam) => beam.step !== fired.step).slice(-2), { step: fired.step, path, text, kind: kinds.get(fired.changes[0].path) ?? "" }]);
    setCarried(fired.step);
    // It goes once it has landed and its line has faded.
    const { step } = fired;
    const timer = window.setTimeout(() => {
      timers.current.delete(timer);
      setList((all) => all.filter((beam) => beam.step !== step));
    }, HOLD_MS + BEAM_FADE_MS);
    timers.current.add(timer);
  }, [fired, arrived, still, root, kinds]);
  return { list, carried };
}

/** One chunk: a place for it from the first frame, then the packet, read up to `read`. Pressing
 *  it goes to the end of the chunk. */
const Packet = memo(function Packet({ index, length, cells, tone, state, read, head, litFrom, litTo, end, onGo }: {
  index: number;
  length: number;
  cells: Cell[];
  tone: Tone[];
  state: PacketState;
  /** The byte count the reading has reached, within this chunk's bytes. */
  read: number;
  head: boolean;
  litFrom: number;
  litTo: number;
  end: number;
  onGo(bytes: number): void;
}) {
  const last = head ? cells.filter((cell) => cell.end <= read).at(-1) : undefined;
  return (
    <button
      className={cx("flow-packet", state)}
      onClick={() => onGo(end)}
      aria-label={`To the end of chunk ${index + 1}, ${length} bytes`}
      title={`chunk ${index + 1} · ${length} B`}
    >
      <span className="flow-n">{index + 1}</span>
      {/* Hidden from a screen reader: it changes many times a second. The walkthrough below
          holds the same recording in a form that can be read. */}
      <span className="flow-capsule" aria-hidden="true">
        {cells.map((cell) => (
          <span
            key={cell.start}
            data-at={cell.start}
            className={cx(
              "flow-cell-b",
              `t-${tone[cell.start]}`,
              cell.cut && "cut",
              cell.end <= read && "read",
              cell === last && "head",
              cell.start >= litFrom && cell.end <= litTo && cell.end <= read && "lit"
            )}
          >
            {cell.text}
          </span>
        ))}
      </span>
      <span className="flow-len">{length} B</span>
    </button>
  );
});

/** The value readable once `arrived` bytes are in, each member laid over an unseen copy of what
 *  it ends as, so the panel is its final height from the first frame. What the last change added
 *  is marked, and waits for the change to reach it when one is on its way. */
function Value({ trace, arrived, fired, carried }: { trace: WalkthroughTrace; arrived: number; fired: Link | null; carried: number }) {
  const { members, typeName } = trace.model;
  const rows = valueRows(members, demoValue(trace, arrived));
  const final = useMemo(() => valueRows(members, demoValue(trace, trace.bytes.length)).map((row) => valueParts(row)), [members, trace]);
  return (
    <section className="flow-value" aria-label="Value readable so far" aria-hidden="true">
      <header>
        <span className="flow-type">{typeName}</span>
        <span>readable now</span>
      </header>
      <div className="flow-members">
        {rows.map((row, index) => {
          const change = fired?.changes.find((each) => each.path === row.path);
          const parts = valueParts(row, change);
          const hit = change !== undefined && parts !== null && change.after === row.text;
          return (
            <div
              key={row.path}
              data-path={row.path}
              className={cx("flow-member", row.container && "container", row.depth > 0 && "inner", parts !== null && "set", hit && "hit")}
            >
              <span className="flow-key">{row.key}</span>
              {!row.container && (
                <span className="flow-cell">
                  <span className="flow-val sizer">{final[index] ? final[index].held + final[index].tail : "nil"}</span>
                  <span className={cx("flow-val", parts === null && "unset", row.streaming && "streaming", `k-${row.kind}`)}>
                    {parts === null ? (
                      "nil"
                    ) : (
                      <>
                        {parts.held}
                        {/* Keyed by the step, so each change is marked once. */}
                        {hit ? (
                          <span key={fired!.step} className={cx("flow-fresh", carried === fired!.step && "carried")}>
                            {parts.fresh + parts.tail}
                          </span>
                        ) : (
                          parts.tail
                        )}
                      </>
                    )}
                  </span>
                </span>
              )}
            </div>
          );
        })}
      </div>
    </section>
  );
}
