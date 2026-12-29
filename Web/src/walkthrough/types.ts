// Mirrors `Sources/StreamParsingSiteTool/Trace/WalkthroughTrace.swift` field for field.
// Swift `nil` optionals are omitted from JSON and typed as `?`.

export interface WalkthroughTrace {
  document: string;
  bytes: number[];
  chunks: Chunk[];
  model: Model;
  steps: Step[];
  result: string;
  verified: Checks;
}

export interface Checks {
  events: boolean;
  states: boolean;
  content: boolean;
  scenes: boolean;
  value: boolean;
}

export interface Chunk {
  index: number;
  offset: number;
  length: number;
  firstStep: number;
  after: ParserFields;
}

export interface ParserFields {
  state: string;
  depth: number;
  // 1 = object, 0 = array, outermost first.
  containers: number[];
  buffer: number[];
  pendingUTF8: number[];
  unicodeRemaining: number;
  unicodeValue: number;
  highSurrogate: number;
  literalKind: number;
  literalIndex: number;
  isKeyToken: boolean;
  stringBeginPending: boolean;
}

export interface Model {
  typeName: string;
  size: number;
  members: Member[];
  tables: FieldTable[];
  inlineStringCapacity: number;
}

export interface Member {
  path: string;
  key: string;
  kind: string;
  offset: number;
  size: number;
  schema: number;
  depth: number;
}

export interface FieldTable {
  schema: number;
  name: string;
  strategy: string;
  threshold: number;
  entries: FieldEntry[];
}

export interface FieldEntry {
  index: number;
  key: string;
  wordBytes: number[];
  keyLength: number;
  kind: string;
  offset: number;
}

export type StepKind =
  | "chunk"
  | "whitespace"
  | "open"
  | "close"
  | "separator"
  | "key"
  | "string"
  | "stringOpen"
  | "run"
  | "escape"
  | "held"
  | "stringClose"
  | "number"
  | "literal"
  | "skip"
  | "finish";

export interface Step {
  index: number;
  chunk: number;
  kind: StepKind;
  cut: boolean;
  offset: number;
  length: number;
  label: string;
  stateBefore: string;
  stateAfter: string;
  depthAfter: number;
  containersAfter: number[];
  calls: Call[];
  scenes: Scene[];
  value: ValueMember[];
  frames: Frame[];
  storage?: Storage;
}

export interface Call {
  method: string;
  text?: string;
  // Absent when the span points into the parser's internal buffer.
  offset?: number;
  length?: number;
  disposition?: string;
  wrote?: string;
  info?: NumberInfo;
}

export interface NumberInfo {
  magnitude: string;
  exponent: number;
  digitCount: number;
  negative: boolean;
  fraction: boolean;
  hasExponent: boolean;
  overflowed: boolean;
}

export interface Frame {
  schema: string;
  pending?: string;
}

export interface ValueMember {
  path: string;
  text?: string;
  changed: boolean;
  streaming: boolean;
}

export interface Storage {
  member: string;
  inlineCount: number;
  blocks: number[];
  tailCount: number;
  tailCapacity: number;
  utf8Count: number;
  inline: boolean;
}

// MARK: Scenes

interface SceneBase {
  // Document offset of scene byte 0; absent when run over the parser's buffer.
  origin?: number;
  verified: boolean;
}

export type Scene =
  | (SceneBase & { kind: "transition"; transition: Transition })
  | (SceneBase & { kind: "carry"; carry: Carry })
  | (SceneBase & { kind: "whitespace"; whitespace: Whitespace })
  | (SceneBase & { kind: "stringRun"; stringRun: StringRun })
  | (SceneBase & { kind: "utf8"; utf8: UTF8 })
  | (SceneBase & { kind: "escape"; escape: Escape })
  | (SceneBase & { kind: "keyMatch"; keyMatch: KeyMatch })
  | (SceneBase & { kind: "numberScan"; numberScan: NumberScan })
  | (SceneBase & { kind: "shortInteger"; shortInteger: ShortInteger })
  | (SceneBase & { kind: "numberWalk"; numberWalk: NumberWalk })
  | (SceneBase & { kind: "conversion"; conversion: Conversion })
  | (SceneBase & { kind: "literal"; literal: Literal })
  | (SceneBase & { kind: "skip"; skip: Skip });

export type SceneKind = Scene["kind"];
export type SceneOf<K extends SceneKind> = Extract<Scene, { kind: K }>;

export interface Transition {
  byte: number;
  before: string;
  after: string;
  depthBefore: number;
  depthAfter: number;
  containers: number[];
}

export interface Carry {
  fields: ParserFields;
  arriving: number;
  first: boolean;
  last: boolean;
}

export interface Whitespace {
  from: number;
  to: number;
  end: number;
  path: string;
  lanes: WhitespaceLane[];
  table: number[];
}

export interface WhitespaceLane {
  offset: number;
  byte: number;
  index: number;
  entry: number;
  isWhitespace: boolean;
}

export interface StringRun {
  from: number;
  to: number;
  end: number;
  peeled: boolean;
  blocks: StringRunBlock[];
  tail: StringRunTail[];
  containsNonASCII: boolean;
  stoppedOn: "quote" | "backslash" | "control" | "chunkEnd";
}

export interface StringRunBlock {
  offset: number;
  bytes: number[];
  isQuote: boolean[];
  isBackslash: boolean[];
  isControl: boolean[];
  hit: boolean[];
  anyHit: boolean;
  hitLane: number;
  scannedAfter: number[];
  nonASCIIAfter: boolean;
}

export interface StringRunTail {
  offset: number;
  byte: number;
  terminates: boolean;
}

export interface UTF8 {
  from: number;
  length: number;
  tables: LookupTable[];
  lanes: UTF8Lane[];
  valid: boolean;
}

export interface LookupTable {
  name: string;
  indexedBy: string;
  entries: number[];
  bitLabels: string[];
}

export interface UTF8Lane {
  lane: number;
  byte: number;
  previous1: number;
  previous2: number;
  previous3: number;
  indices: number[];
  values: number[];
  special: number;
  mustContinue: number;
  error: number;
  role: string;
  live: boolean;
}

export interface Escape {
  form: "simple" | "unicode" | "surrogatePair";
  source: number[];
  selector: number;
  tableEntry?: number;
  quads: HexQuad[];
  scalar?: string;
  decoded: number[];
  decodedText: string;
  fused: boolean;
}

export interface HexQuad {
  digits: number[];
  nibbles: number[];
  value: number;
  role: string;
}

export interface KeyMatch {
  table: number;
  key: string;
  bytes: number[];
  wordBytes: number[];
  length: number;
  inPlace: boolean;
  steps: KeyMatchStep[];
  matched: number;
  shipped: number;
}

export interface KeyMatchStep {
  entry: number;
  wordEqual: boolean;
  lengthEqual: boolean;
  tailChecked: boolean;
  tailEqual: boolean;
  hit: boolean;
}

export interface NumberScan {
  from: number;
  to: number;
  end: number;
  tables: LookupTable[];
  lanes: NumberLane[];
  cut: boolean;
}

export interface NumberLane {
  lane: number;
  byte: number;
  indices: number[];
  values: number[];
  hit: boolean;
  live: boolean;
}

export interface ShortInteger {
  digitCount: number;
  loadFrom: number;
  steps: SWARStep[];
  value: string;
  fromBuffer: boolean;
}

export interface SWARStep {
  label: string;
  op: string;
  bytes: number[];
  hex: string;
}

export interface NumberWalk {
  text: string;
  segments: NumberSegment[];
  info: NumberInfo;
  fromBuffer: boolean;
}

export interface NumberSegment {
  role: "sign" | "integer" | "point" | "fraction" | "exponentMark" | "exponentSign" | "exponent";
  from: number;
  length: number;
  text: string;
  magnitudeAfter: string;
}

export interface Conversion {
  member: string;
  // `exact` is Clinger's fast path.
  tier: "int" | "exact" | "eiselLemire";
  info: NumberInfo;
  stored: string;
  storedBits?: string;
  exact?: Exact;
  eiselLemire?: EiselLemire;
}

export interface Exact {
  significand: string;
  power: number;
  scale: string;
  divides: boolean;
}

export interface EiselLemire {
  magnitude: string;
  exponent: number;
  leadingZeros: number;
  normalized: string;
  tableIndex: number;
  tableHigh: string;
  tableLow: string;
  firstHigh: string;
  firstLow: string;
  precisionMask: string;
  secondMultiply: boolean;
  productHigh: string;
  productLow: string;
  upperBit: number;
  shift: number;
  mantissaWide: string;
  roundBit: number;
  mantissaRounded: string;
  carried: boolean;
  power2: number;
  biasedExponent: number;
  mantissa: string;
  sign: number;
  bits: string;
  value: string;
}

export interface Literal {
  text: string;
  bytes: number[];
  whole: boolean;
  word?: string;
  expected?: string;
  indexBefore: number;
  indexAfter: number;
  literalLength: number;
}

export interface Skip {
  key: string;
  from: number;
  end: number;
  startDepth: number;
  steps: SkipStep[];
}

export interface SkipStep {
  offset: number;
  byte: number;
  action: string;
  scanner?: string;
  next: number;
  depthBefore: number;
  depthAfter: number;
  emits: boolean;
}
