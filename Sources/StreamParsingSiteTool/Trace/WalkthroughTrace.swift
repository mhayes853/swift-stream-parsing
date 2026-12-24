import Foundation

// The shape of `Web/generated/walkthrough.json`: one document, fed to the shipped parser in the
// chunks written in `WalkthroughRecorder`, as one list of steps.
//
// A step is a stretch of input the parser deals with in one go -- a structural byte, a key, a run
// of string content, an escape, a number -- and it carries three things: the sink calls the real
// parse made while consuming it, the value and frame stack the real `PartialSink` held afterwards,
// and the *scenes*, which are the kernels that ran over those bytes, stepped out.
//
// Nothing here is described from memory. The calls, frames, values and parser fields are read off
// the shipped types during a real parse. A scene's intermediates are mirrored with the same
// `package` primitives the kernel uses and then held to something the parse observably did: the
// span the sink was handed, the `NumberInfo` it received, the field index the frame recorded, the
// `Double` that was stored. `verified` carries each of those checks into the bundle and
// `./Web/generate` fails if any is false.

struct WalkthroughTrace: Encodable {
  var generatedAt: String
  var document: String
  var bytes: [UInt8]
  var chunks: [Chunk]
  var model: Model
  var steps: [Step]
  /// The finished value, printed.
  var result: String
  var verified: Checks

  struct Checks: Encodable {
    /// Every step's predicted sink calls are the calls the parser made, in order.
    var events: Bool
    /// The state, depth and container bits written on each step are the parser's own fields after
    /// consuming exactly that prefix of the same chunks.
    var states: Bool
    /// String content delivered in each chunk is the decoded content the steps in it account for.
    var content: Bool
    /// Every scene agrees with what the parse observably did.
    var scenes: Bool
    /// The parse produced the value the document describes.
    var value: Bool

    var all: Bool { self.events && self.states && self.content && self.scenes && self.value }
  }

  struct Chunk: Encodable {
    var index: Int
    var offset: Int
    var length: Int
    var firstStep: Int
    /// The parser's fields once `parse(_:into:)` returned for this chunk.
    var after: ParserFields
  }

  /// What the parser holds between calls. Read off the shipped `JSONParser`.
  struct ParserFields: Encodable, Equatable {
    var state: String
    var depth: Int
    /// One entry per open container, outermost first: 1 for an object, 0 for an array.
    var containers: [Int]
    /// The token bytes the parser is carrying for a key or number the chunk cut.
    var buffer: [UInt8]
    /// A UTF-8 sequence the chunk cut, held until its continuation bytes arrive.
    var pendingUTF8: [UInt8]
    var unicodeRemaining: Int
    var unicodeValue: Int
    var highSurrogate: Int
    var literalKind: Int
    var literalIndex: Int
    var isKeyToken: Bool
    var stringBeginPending: Bool
  }

  struct Model: Encodable {
    var typeName: String
    var size: Int
    var members: [Member]
    var tables: [FieldTable]
    var inlineStringCapacity: Int
  }

  struct Member: Encodable {
    /// `usage.in` for a nested member.
    var path: String
    var key: String
    var kind: String
    var offset: Int
    var size: Int
    var schema: Int
    var depth: Int
  }

  struct FieldTable: Encodable {
    var schema: Int
    var name: String
    var strategy: String
    var threshold: Int
    var entries: [FieldEntry]
  }

  struct FieldEntry: Encodable {
    var index: Int
    var key: String
    var wordBytes: [UInt8]
    var keyLength: Int
    var kind: String
    var offset: Int
  }

  struct Step: Encodable {
    var index: Int
    var chunk: Int
    /// `chunk`, `whitespace`, `open`, `close`, `separator`, `key`, `string`, `stringOpen`, `run`,
    /// `escape`, `held`, `stringClose`, `number`, `literal`, `skip`, `finish`. A token the chunk cut
    /// adds `cut: true` and is finished by a later step of the same kind.
    var kind: String
    var cut: Bool
    /// The bytes of the document this step consumes.
    var offset: Int
    var length: Int
    var label: String
    var stateBefore: String
    var stateAfter: String
    var depthAfter: Int
    var containersAfter: [Int]
    var calls: [Call]
    var scenes: [Scene]
    /// The value and frame stack once this step's calls have been made.
    var value: [ValueMember]
    var frames: [Frame]
    var storage: Storage?
  }

  struct Call: Encodable {
    var method: String
    var text: String?
    /// Where the span sits in the document, when it points into the caller's buffer. A span into
    /// the parser's own buffer -- an unescaped string, a token a chunk cut -- has none.
    var offset: Int?
    var length: Int?
    var disposition: String?
    /// The member the call stored into.
    var wrote: String?
    var info: Number?
  }

  struct Number: Encodable, Equatable {
    var magnitude: String
    var exponent: Int
    var digitCount: Int
    var negative: Bool
    var fraction: Bool
    var hasExponent: Bool
    var overflowed: Bool
  }

  struct Frame: Encodable {
    var schema: String
    var pending: String?
  }

  struct ValueMember: Encodable {
    var path: String
    /// nil until the parser has written the member.
    var text: String?
    var changed: Bool
    var streaming: Bool
  }

  /// The physical storage of the one long string member, read off the `StreamString`.
  struct Storage: Encodable, Equatable {
    var member: String
    var inlineCount: Int
    var blocks: [Int]
    var tailCount: Int
    var tailCapacity: Int
    var utf8Count: Int
    var inline: Bool
  }

  // MARK: Scenes

  struct Scene: Encodable {
    var kind: String
    /// The document offset that offset 0 of this scene's bytes sits at; nil when the kernel ran
    /// over the parser's buffer rather than the caller's.
    var origin: Int?
    var verified: Bool
    var transition: Transition? = nil
    var carry: Carry? = nil
    var whitespace: Whitespace? = nil
    var stringRun: StringRun? = nil
    var utf8: UTF8? = nil
    var escape: Escape? = nil
    var keyMatch: KeyMatch? = nil
    var numberScan: NumberScan? = nil
    var shortInteger: ShortInteger? = nil
    var numberWalk: NumberWalk? = nil
    var conversion: Conversion? = nil
    var literal: Literal? = nil
    var skip: Skip? = nil
  }

  /// A structural byte: one rung of the ladder.
  struct Transition: Encodable {
    var byte: UInt8
    var before: String
    var after: String
    var depthBefore: Int
    var depthAfter: Int
    var containers: [Int]
  }

  /// A chunk boundary: what `parse` left in the parser, and what the next call picks up.
  struct Carry: Encodable {
    var fields: ParserFields
    var arriving: Int
    var first: Bool
    var last: Bool
  }

  struct Whitespace: Encodable {
    var from: Int
    var to: Int
    var end: Int
    /// `scalar` under sixteen bytes to the chunk end, `vector` otherwise.
    var path: String
    var lanes: [WhitespaceLane]
    var table: [UInt8]
  }

  struct WhitespaceLane: Encodable {
    var offset: Int
    var byte: UInt8
    var index: Int
    var entry: UInt8
    var isWhitespace: Bool
  }

  struct StringRun: Encodable {
    var from: Int
    var to: Int
    var end: Int
    /// The byte at `from` already ends the run, so no vector is loaded.
    var peeled: Bool
    var blocks: [StringRunBlock]
    var tail: [StringRunTail]
    var containsNonASCII: Bool
    /// `quote`, `backslash`, `control` or `chunkEnd`.
    var stoppedOn: String
  }

  struct StringRunBlock: Encodable {
    var offset: Int
    var bytes: [UInt8]
    var isQuote: [Bool]
    var isBackslash: [Bool]
    var isControl: [Bool]
    var hit: [Bool]
    var anyHit: Bool
    var hitLane: Int
    var scannedAfter: [UInt8]
    var nonASCIIAfter: Bool
  }

  struct StringRunTail: Encodable {
    var offset: Int
    var byte: UInt8
    var terminates: Bool
  }

  struct UTF8: Encodable {
    var from: Int
    var length: Int
    var tables: [LookupTable]
    var lanes: [UTF8Lane]
    var valid: Bool
  }

  struct LookupTable: Encodable {
    var name: String
    var indexedBy: String
    var entries: [UInt8]
    var bitLabels: [String]
  }

  struct UTF8Lane: Encodable {
    var lane: Int
    var byte: UInt8
    var previous1: UInt8
    var previous2: UInt8
    var previous3: UInt8
    var indices: [Int]
    var values: [UInt8]
    var special: UInt8
    var mustContinue: UInt8
    var error: UInt8
    var role: String
    var live: Bool
  }

  struct Escape: Encodable {
    /// `simple`, `unicode` or `surrogatePair`.
    var form: String
    var source: [UInt8]
    var selector: UInt8
    /// The simple-escape table's cell for the selector, when the form is `simple`.
    var tableEntry: UInt8?
    var quads: [HexQuad]
    var scalar: String?
    var decoded: [UInt8]
    var decodedText: String
    /// Whether the whole escape was in the chunk, so it decoded in one call.
    var fused: Bool
  }

  struct HexQuad: Encodable {
    var digits: [UInt8]
    var nibbles: [Int]
    var value: Int
    var role: String
  }

  struct KeyMatch: Encodable {
    var table: Int
    var key: String
    var bytes: [UInt8]
    var wordBytes: [UInt8]
    var length: Int
    /// The key's bytes came from the caller's buffer, not the parser's.
    var inPlace: Bool
    var steps: [KeyMatchStep]
    var matched: Int
    /// The frame's pending field after the real `key` call.
    var shipped: Int
  }

  struct KeyMatchStep: Encodable {
    var entry: Int
    var wordEqual: Bool
    var lengthEqual: Bool
    var tailChecked: Bool
    var tailEqual: Bool
    var hit: Bool
  }

  struct NumberScan: Encodable {
    var from: Int
    var to: Int
    var end: Int
    var tables: [LookupTable]
    var lanes: [NumberLane]
    /// The run reached the end of the chunk, so the token may continue in the next one.
    var cut: Bool
  }

  struct NumberLane: Encodable {
    var lane: Int
    var byte: UInt8
    var indices: [Int]
    var values: [UInt8]
    var hit: Bool
    var live: Bool
  }

  struct ShortInteger: Encodable {
    var digitCount: Int
    var loadFrom: Int
    var steps: [SWARStep]
    var value: String
    var fromBuffer: Bool
  }

  struct SWARStep: Encodable {
    var label: String
    var op: String
    var bytes: [UInt8]
    var hex: String
  }

  /// `emitGeneralNumber`: the grammar walked as segments, accumulating one magnitude.
  struct NumberWalk: Encodable {
    var text: String
    var segments: [NumberSegment]
    var info: Number
    var fromBuffer: Bool
  }

  struct NumberSegment: Encodable {
    /// `sign`, `integer`, `point`, `fraction`, `exponentMark`, `exponentSign`, `exponent`.
    var role: String
    var from: Int
    var length: Int
    var text: String
    var magnitudeAfter: String
  }

  struct Conversion: Encodable {
    var member: String
    /// `int`, `exact` (Clinger: one multiply or divide by an exact power of ten) or `eiselLemire`.
    var tier: String
    var info: Number
    var stored: String
    var storedBits: String?
    var exact: Exact?
    var eiselLemire: EiselLemire?
  }

  struct Exact: Encodable {
    var significand: String
    var power: Int
    var scale: String
    var divides: Bool
  }

  struct EiselLemire: Encodable {
    var magnitude: String
    var exponent: Int
    var leadingZeros: Int
    var normalized: String
    var tableIndex: Int
    var tableHigh: String
    var tableLow: String
    var firstHigh: String
    var firstLow: String
    var precisionMask: String
    var secondMultiply: Bool
    var productHigh: String
    var productLow: String
    var upperBit: Int
    var shift: Int
    var mantissaWide: String
    var roundBit: Int
    var mantissaRounded: String
    var carried: Bool
    var power2: Int
    var biasedExponent: Int
    var mantissa: String
    var sign: Int
    var bits: String
    var value: String
  }

  struct Literal: Encodable {
    var text: String
    var bytes: [UInt8]
    /// The whole literal was in the chunk: one unaligned 32-bit load compared against a constant.
    var whole: Bool
    var word: String?
    var expected: String?
    /// The literal's bytes matched so far, when the chunk cut it.
    var indexBefore: Int
    var indexAfter: Int
    var literalLength: Int
  }

  struct Skip: Encodable {
    var key: String
    var from: Int
    var end: Int
    var startDepth: Int
    var steps: [SkipStep]
  }

  struct SkipStep: Encodable {
    var offset: Int
    var byte: UInt8
    var action: String
    var scanner: String?
    var next: Int
    var depthBefore: Int
    var depthAfter: Int
    var emits: Bool
  }
}

func traceHex(_ value: UInt64, width: Int = 0) -> String {
  let digits = String(value, radix: 16, uppercase: true)
  return "0x" + String(repeating: "0", count: max(0, width - digits.count)) + digits
}
