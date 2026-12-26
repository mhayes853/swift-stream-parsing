import type { Call, Frame, Member, Step, Storage, ValueMember, WalkthroughTrace } from "../types";

// The few words the walkthrough does use: what a step is called, and what to say about a step
// that ran no kernel.

const OPEN: Record<string, string> = { "{": "Object opens", "[": "Array opens" };
const CLOSE: Record<string, string> = { "}": "Object closes", "]": "Array closes" };

export function stepTitle(step: Step, chunkCount: number): string {
  switch (step.kind) {
    case "chunk": return `parse() call ${step.chunk + 1} of ${chunkCount}`;
    case "finish": return "finish()";
    case "whitespace": return "Whitespace";
    case "open": return OPEN[step.label] ?? "Container opens";
    case "close": return CLOSE[step.label] ?? "Container closes";
    case "separator": return step.label === ":" ? "Colon" : "Comma";
    case "key": return `Key ${step.label}`;
    case "string": return `String ${step.label}`;
    case "stringOpen": return "Opening quote";
    case "run": return "String content";
    case "escape": return step.cut ? "Escape, cut by the chunk" : `Escape ${step.label}`;
    case "held": return step.cut ? "Character cut by the chunk" : `Character ${step.label} completed`;
    case "stringClose": return "Closing quote";
    case "number": return step.cut ? "Number, cut by the chunk" : `Number ${step.label}`;
    case "literal": return step.cut ? "Literal, cut by the chunk" : "Literal";
    case "skip": return "Skipped value";
  }
}

export const isCall = (part: string) => /^\w+\(\)$/.test(part);

/** A title with the calls in it apart from the words, since they are set in the code's typeface: the
 *  two halves of a `()` in the headline's read as a zero. */
export const splitCalls = (title: string): string[] => title.split(/(\b\w+\(\))/).filter((part) => part !== "");

/** What happened on a step that has no scene to say it. */
export function plainNote(step: Step): { op: string; note: string } {
  switch (step.kind) {
    case "stringOpen":
      return step.stateAfter === "inKey"
        ? { op: "state = inKey", note: "The key does not end in this chunk, so its bytes go to the parser's buffer." }
        : { op: "stringBegin", note: "The string does not end in this chunk. The sink opens it and takes the content a piece at a time." };
    case "stringClose":
      return step.stateAfter === "afterKey"
        ? { op: "key", note: "The quote ends the key. It is matched from the buffer where the cut left it." }
        : { op: "stringEnd", note: "The quote ends the string. Nothing was copied to find it." };
    case "escape":
      return { op: "state = unicode", note: "The chunk ends inside the escape. The digits read so far are kept as a number, not as bytes." };
    case "held":
      return step.cut
        ? { op: "pendingUTF8", note: "The chunk ends inside a character. Its bytes are held back so the sink never sees half of one." }
        : { op: "stringChunk", note: "The held bytes and the ones that just arrived are handed over as one character." };
    case "finish":
      return { op: "finish", note: "No token is open and every container is closed, so the document is complete." };
    default:
      return { op: step.stateAfter, note: "" };
  }
}

/** A sink call the way it would be written at the call site. */
export function callText(call: Call): string {
  const argument = call.text === undefined ? "" : JSON.stringify(call.text);
  return `${call.method}(${argument})`;
}

/** A call in the sink's log: the step that made it, and whether that is the one on screen. */
export interface LoggedCall {
  step: number;
  call: Call;
  now: boolean;
}

/** The sink's last `limit` calls, the newest first. `made` is whether the step on screen has made
 *  its own yet. */
export function callLog(trace: WalkthroughTrace, step: Step, made: boolean, limit: number): LoggedCall[] {
  const log: LoggedCall[] = [];
  for (let index = made ? step.index : step.index - 1; index >= 0 && log.length < limit; index--) {
    const { calls } = trace.steps[index];
    for (let i = calls.length - 1; i >= 0 && log.length < limit; i--) log.push({ step: index, call: calls[i], now: index === step.index });
  }
  return log;
}

export interface ValueRow {
  path: string;
  key: string;
  kind: string;
  depth: number;
  /** A nested struct's own line: it has members but no value of its own. */
  container: boolean;
  text?: string;
  changed: boolean;
  streaming: boolean;
}

/** The value panel's rows: the model's members in declaration order with what the parser has
 *  written into each so far. */
export function valueRows(members: Member[], value: ValueMember[]): ValueRow[] {
  const byPath = new Map(value.map((v) => [v.path, v]));
  return members.map((member) => {
    const written = byPath.get(member.path);
    return {
      path: member.path,
      key: member.key,
      kind: member.kind,
      depth: member.depth,
      container: member.kind === "object",
      text: written?.text,
      changed: written?.changed ?? false,
      streaming: written?.streaming ?? false
    };
  });
}

/** How a member's value is printed: strings quoted, everything else as the parser stored it. */
export function valueText(row: ValueRow): string | undefined {
  if (row.text === undefined) return undefined;
  return row.kind === "StreamString" ? `"${row.text}` + (row.streaming ? "" : '"') : row.text;
}

/** What the panels beside the stage show. */
export interface PanelState {
  state: string;
  /** The state the step moved out of, once it has. */
  was?: string;
  depth: number;
  containers: number[];
  frames: Frame[];
  value: ValueMember[];
  storage?: Storage;
  /** Whether the step's sink calls have been made yet. */
  made: boolean;
}

/**
 * A step's effects land on its last beat. Until then the panels hold what the step before left,
 * so the value changes when the kernel that produced it finishes and not when its first
 * instruction is drawn.
 */
export function panelState(trace: WalkthroughTrace, step: Step, settled: boolean): PanelState {
  if (settled) {
    return {
      state: step.stateAfter,
      was: step.stateBefore === step.stateAfter ? undefined : step.stateBefore,
      depth: step.depthAfter,
      containers: step.containersAfter,
      frames: step.frames,
      value: step.value,
      storage: step.storage,
      made: true
    };
  }
  const before: Step | undefined = trace.steps[step.index - 1];
  return {
    state: step.stateBefore,
    depth: before?.depthAfter ?? 0,
    containers: before?.containersAfter ?? [],
    frames: before?.frames ?? [],
    // Whatever the step before changed has already been shown changing.
    value: (before?.value ?? step.value).map((member) => ({ ...member, changed: false })),
    storage: before?.storage,
    made: false
  };
}
