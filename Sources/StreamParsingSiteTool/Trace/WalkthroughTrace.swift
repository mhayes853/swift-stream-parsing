import Foundation

// Wire schema for `Web/generated/walkthrough.json`; mirrored field-for-field in
// `Web/src/walkthrough/types.ts`.

struct WalkthroughTrace: Encodable {
  var document: String
  var bytes: [UInt8]
  var chunks: [Chunk]
  var model: Model
  var steps: [Step]
  var result: String
  var verified: Checks

  struct Checks: Encodable {
    var events: Bool
    var states: Bool
    var content: Bool
    var scenes: Bool
    var value: Bool

    var all: Bool { self.events && self.states && self.content && self.scenes && self.value }
  }

  struct Chunk: Encodable {
    var index: Int
    var offset: Int
    var length: Int
    var firstStep: Int
    var after: ParserFields
  }

  struct ParserFields: Encodable, Equatable {
    var state: String
    var depth: Int
    // 1 = object, 0 = array, outermost first.
    var containers: [Int]
    var buffer: [UInt8]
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
    var kind: String
    var cut: Bool
    var offset: Int
    var length: Int
    var label: String
    var stateBefore: String
    var stateAfter: String
    var depthAfter: Int
    var containersAfter: [Int]
    var calls: [Call]
    var scenes: [Scene]
    var value: [ValueMember]
    var frames: [Frame]
    var storage: Storage?
  }

  struct Call: Encodable {
    var method: String
    var text: String?
    // Document offset when borrowed from caller buffer; nil when from parser buffer.
    var offset: Int?
    var length: Int?
    var disposition: String?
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
    var text: String?
    var changed: Bool
    var streaming: Bool
  }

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
    // Document offset of scene byte 0, or nil when over the parser's buffer.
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

  struct Transition: Encodable {
    var byte: UInt8
    var before: String
    var after: String
    var depthBefore: Int
    var depthAfter: Int
    var containers: [Int]
  }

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
    var peeled: Bool
    var blocks: [StringRunBlock]
    var tail: [StringRunTail]
    var containsNonASCII: Bool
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
    var form: String
    var source: [UInt8]
    var selector: UInt8
    var tableEntry: UInt8?
    var quads: [HexQuad]
    var scalar: String?
    var decoded: [UInt8]
    var decodedText: String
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
    var inPlace: Bool
    var steps: [KeyMatchStep]
    var matched: Int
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

  struct NumberWalk: Encodable {
    var text: String
    var segments: [NumberSegment]
    var info: Number
    var fromBuffer: Bool
  }

  struct NumberSegment: Encodable {
    var role: String
    var from: Int
    var length: Int
    var text: String
    var magnitudeAfter: String
  }

  struct Conversion: Encodable {
    var member: String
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
    var whole: Bool
    var word: String?
    var expected: String?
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
