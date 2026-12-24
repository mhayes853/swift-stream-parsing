import Foundation

@testable import StreamParsingCore

// Records the walkthrough: one document, parsed by the shipped parser in the chunks below, split
// into the steps the site plays back.
//
// Two things run over the same bytes. The first is the real parse: `JSONParser` fed each chunk in
// turn, writing through a real `PartialSink`, with every sink call and the parser's fields after
// every `parse` kept. The second is the walk in `Walker`, which divides each chunk into steps by
// following the parser's ladder at token granularity and attaches the kernels that ran. The walk
// is held to the parse at every point they can be compared -- see `WalkthroughTrace.Checks`.
//
// Every chunk is under 64 bytes, as a model's streamed output is. That keeps the whole parse on
// the scalar ladder: the 64-byte structural and skip block walks need a full block ahead of the
// cursor and are not part of this recording.

enum WalkthroughRecorder {
  /// A streamed reply. Between them the members reach an in-place key, a key the chunk cuts, the
  /// eight-digit integer kernel, a string with a `\u` escape, simple escapes and raw multi-byte
  /// UTF-8 that outgrows its inline storage, a subtree the model has no member for, a nested
  /// object with whitespace, a seventeen-digit fraction, and a literal.
  static let document =
    #"{"id":4821,"model":"fable-5","text":"Caf\u00e9 \"au lait\" 😀 costs €4 — streamed a chunk at a time, read between chunks","logprobs":{"tokens":[-0.12,-1.5e-3],"top":null},"usage":{"in": 12, "out": 7},"score":0.98765432109876543,"done":true}"#

  /// Where the feed is cut: `plus` bytes into the first occurrence of `marker`.
  static let cuts: [(marker: String, plus: Int)] = [
    (#""model""#, 4),  // inside a key
    (#"\u00e9"#, 4),  // inside a unicode escape
    ("😀", 2),  // inside a four-byte UTF-8 sequence
    ("at a time", 4),  // inside a run of plain content
    (#""logprobs""#, 0), (#""usage""#, 0),  // the skipped subtree whole in one chunk
    ("0.98765432109876543", 6),  // inside a number
    ("true", 2)  // inside a literal
  ]

  struct Failure: Error, CustomStringConvertible {
    var description: String
  }

  static func chunkRanges(_ bytes: [UInt8]) throws -> [Range<Int>] {
    var offsets: [Int] = []
    for cut in Self.cuts {
      let marker = Array(cut.marker.utf8)
      guard
        let at = (0...(bytes.count - marker.count)).first(where: {
          Array(bytes[$0..<($0 + marker.count)]) == marker
        })
      else { throw Failure(description: "cut marker \(cut.marker) is not in the document") }
      offsets.append(at + cut.plus)
    }
    guard offsets == offsets.sorted(), Set(offsets).count == offsets.count else {
      throw Failure(description: "cuts are not in document order")
    }
    let edges = [0] + offsets + [bytes.count]
    let ranges = zip(edges, edges.dropFirst()).map { $0..<$1 }
    guard ranges.allSatisfy({ $0.count > 0 && $0.count < 64 }) else {
      throw Failure(description: "every chunk must hold 1...63 bytes to stay on the ladder")
    }
    return ranges
  }

  static func fields(_ parser: borrowing JSONParser) -> W.ParserFields {
    let depth = parser.depth
    return W.ParserFields(
      state: String(describing: parser.state), depth: depth,
      containers: (0..<depth).map { Int((parser.containers >> UInt64($0)) & 1) },
      buffer: (0..<Int(parser.bufferCount)).map { parser.bufferBase[$0] },
      pendingUTF8: (0..<Int(parser.pendingUTF8Count)).map {
        UInt8(truncatingIfNeeded: parser.pendingUTF8 >> UInt64(8 * $0))
      }, unicodeRemaining: Int(parser.unicodeRemaining), unicodeValue: Int(parser.unicodeValue),
      highSurrogate: Int(parser.highSurrogate), literalKind: Int(parser.literalKind),
      literalIndex: Int(parser.literalIndex), isKeyToken: parser.isKeyToken,
      stringBeginPending: parser.stringBeginPending)
  }

  /// One real parse of `pieces`, each handed to `parse` as its own buffer.
  static func parse(_ pieces: [[UInt8]], finishing: Bool) throws -> (
    calls: [[WalkCall]], after: [W.ParserFields], reply: WalkReply, failure: StreamSinkFailure?
  ) {
    var reply = WalkReply()
    var calls: [[WalkCall]] = []
    var after: [W.ParserFields] = []
    var failure: StreamSinkFailure?
    try withUnsafeMutablePointer(to: &reply) { root in
      var sink = WalkSink(root: root)
      var parser = JSONParser()
      for piece in pieces {
        // A buffer of exactly the chunk's size, so nothing past it is readable by accident.
        let storage = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: max(piece.count, 1))
        defer { storage.deallocate() }
        _ = storage.initialize(from: piece)
        let buffer = UnsafeBufferPointer(start: storage.baseAddress, count: piece.count)
        sink.base = UnsafeRawPointer(storage.baseAddress!)
        sink.count = piece.count
        try parser.parse(buffer, into: &sink)
        calls.append(sink.calls)
        sink.calls.removeAll()
        after.append(Self.fields(parser))
      }
      if finishing {
        sink.base = nil
        sink.count = 0
        try parser.finish(into: &sink)
        calls.append(sink.calls)
        after.append(Self.fields(parser))
      }
      failure = sink.streamFailure
    }
    return (calls, after, reply, failure)
  }

  static func record(generatedAt: String) throws -> WalkthroughTrace {
    let bytes = Array(Self.document.utf8)
    let ranges = try Self.chunkRanges(bytes)
    let real = try Self.parse(ranges.map { Array(bytes[$0]) }, finishing: true)

    var walker = Walker(bytes: bytes, ranges: ranges)
    var chunks: [W.Chunk] = []
    var before = Self.fields(JSONParser())
    for (index, range) in ranges.enumerated() {
      let firstStep = walker.steps.count
      try walker.walk(chunk: index, range: range, before: before, after: real.after[index], calls: real.calls[index])
      chunks.append(
        W.Chunk(
          index: index, offset: range.lowerBound, length: range.count, firstStep: firstStep,
          after: real.after[index]))
      before = real.after[index]
    }
    walker.finish(calls: real.calls[ranges.count], after: real.after[ranges.count])

    // The independent oracle for the value: Foundation's parse of the same document.
    let expected = try JSONSerialization.jsonObject(with: Data(bytes)) as? [String: Any]
    let usage = expected?["usage"] as? [String: Any]
    // Foundation finds the number; the standard library converts it. On Linux `JSONSerialization`
    // hands a seventeen-digit literal back as an `NSDecimalNumber` whose `doubleValue` is two ULPs
    // from the correctly rounded double, so comparing against that would fail a parser that is
    // right. Its decimal text is exact, and `Double.init(_:)` on it is `strtod`.
    let score = (expected?["score"] as? NSNumber).flatMap { Double($0.stringValue) }
    let reply = real.reply
    let valueOK =
      real.failure == nil && reply.id == expected?["id"] as? Int
      && reply.model.map { String($0) } == expected?["model"] as? String
      && reply.text.map { String($0) } == expected?["text"] as? String
      && reply.usage.input == usage?["in"] as? Int && reply.usage.output == usage?["out"] as? Int
      && reply.score == score && reply.done == expected?["done"] as? Bool
      && reply.id != nil && reply.text != nil && reply.score != nil && reply.done != nil

    let result =
      "Reply(id: \(reply.id.map(String.init) ?? "nil"), model: \"\(reply.model.map { String($0) } ?? "")\", "
      + "text: \"\(reply.text.map { String($0) } ?? "")\", usage: Usage(in: \(reply.usage.input ?? -1), "
      + "out: \(reply.usage.output ?? -1)), score: \(reply.score ?? .nan), done: \(reply.done ?? false))"

    let tables = WalkModel.schemas.enumerated().compactMap { index, entry in
      entry.schema.fields.map { WalkthroughScenes.fieldTable(schema: index, name: entry.name, $0) }
    }
    return WalkthroughTrace(
      generatedAt: generatedAt, document: Self.document, bytes: bytes, chunks: chunks,
      model: W.Model(
        typeName: "Reply", size: MemoryLayout<WalkReply>.size, members: WalkModel.members(),
        tables: tables, inlineStringCapacity: StreamString.inlineCapacity),
      steps: walker.steps, result: result,
      verified: W.Checks(
        events: walker.eventsOK, states: walker.statesOK, content: walker.contentOK,
        scenes: walker.steps.allSatisfy { $0.scenes.allSatisfy(\.verified) }, value: valueOK))
  }
}

// MARK: - The walk

/// Divides the chunks into steps. Its control flow is the ladder's at token granularity; what it
/// claims is checked against the real parse as it goes, and `problems` names anything that is not.
struct Walker {
  let bytes: [UInt8]
  let ranges: [Range<Int>]
  var steps: [W.Step] = []
  var eventsOK = true
  var statesOK = true
  var contentOK = true
  var problems: [String] = []

  // What the walk carries between steps.
  private var state = "value"
  private var depth = 0
  private var containers: UInt64 = 0
  private var lastKey = ""
  private var values: [String: String] = [:]
  private var frames: [(schema: Int, pending: Int32)] = []
  private var storage = WalkModel.storage(WalkReply())
  private var openString: String?

  // The string or key the cursor is inside, when a chunk ends in one.
  private var stringIsKey = false
  private var keyBytes: [UInt8] = []
  private var escapeStart: Int?

  // The chunk being walked.
  private var chunk = 0
  private var view = KernelBytes([], origin: 0)
  private var a = 0
  private var b = 0
  private var i = 0
  private var queue: ArraySlice<WalkCall> = []

  private static let quote: UInt8 = 0x22
  private static let backslash: UInt8 = 0x5C

  init(bytes: [UInt8], ranges: [Range<Int>]) {
    self.bytes = bytes
    self.ranges = ranges
  }

  private var topIsObject: Bool {
    self.depth > 0 && (self.containers >> UInt64(self.depth - 1)) & 1 == 1
  }

  private var containerBits: [Int] {
    (0..<self.depth).map { Int((self.containers >> UInt64($0)) & 1) }
  }

  private func text(_ range: Range<Int>) -> String {
    String(decoding: self.bytes[range], as: UTF8.self)
  }

  private mutating func problem(_ message: String) {
    self.problems.append("chunk \(self.chunk) @\(self.i): \(message)")
  }

  // MARK: Calls

  private mutating func pop(_ method: String) -> WalkCall? {
    guard let next = self.queue.first, next.method == method else {
      self.eventsOK = false
      self.problem("expected \(method), the parser called \(self.queue.first?.method ?? "nothing")")
      return nil
    }
    self.queue.removeFirst()
    return next
  }

  // MARK: Steps

  /// The parser's own fields after exactly `end` bytes of the same chunks.
  private func prefix(_ end: Int) -> W.ParserFields? {
    var pieces: [[UInt8]] = []
    for range in self.ranges where range.lowerBound < end {
      pieces.append(Array(self.bytes[range.lowerBound..<min(range.upperBound, end)]))
    }
    return try? WalkthroughRecorder.parse(pieces, finishing: false).after.last
  }

  private mutating func add(
    kind: String, cut: Bool = false, range: Range<Int>, label: String, before: String,
    calls: [WalkCall] = [], scenes: [W.Scene] = [], check: Bool = true
  ) {
    let previous = self.values
    for call in calls {
      self.values = call.values
      self.frames = call.frames
      self.storage = call.storage
      if call.method == "stringBegin" { self.openString = call.wrote }
      if call.method == "stringEnd" { self.openString = nil }
    }
    if check, let real = self.prefix(range.upperBound) {
      if real.state != self.state || real.depth != self.depth || real.containers != self.containerBits {
        self.statesOK = false
        self.problem(
          "after \(kind) \(label): walk says \(self.state)/\(self.depth), parser says \(real.state)/\(real.depth)")
      }
    }
    let origin = self.a
    self.steps.append(
      W.Step(
        index: self.steps.count, chunk: self.chunk, kind: kind, cut: cut, offset: range.lowerBound,
        length: range.count, label: label, stateBefore: before, stateAfter: self.state,
        depthAfter: self.depth, containersAfter: self.containerBits,
        calls: calls.map { call in
          W.Call(
            method: call.method, text: call.text, offset: call.offset.map { $0 + origin },
            length: call.bytes?.count, disposition: call.disposition, wrote: call.wrote,
            info: call.info.map(WalkthroughScenes.number))
        }, scenes: scenes,
        value: WalkModel.paths.map { path in
          W.ValueMember(
            path: path, text: self.values[path], changed: self.values[path] != previous[path],
            streaming: self.openString == path)
        },
        frames: self.frames.map { frame in
          W.Frame(
            schema: frame.schema >= 0 ? WalkModel.schemas[frame.schema].name : "?",
            pending: frame.schema >= 0
              ? WalkSink.fieldName(WalkModel.schemas[frame.schema].schema, at: frame.pending) : nil)
        }, storage: self.values["text"] != nil || self.openString == "text" ? self.storage : nil))
  }

  private func transition(_ byte: UInt8, before: String, depthBefore: Int) -> W.Scene {
    W.Scene(
      kind: "transition", origin: self.a, verified: true,
      transition: W.Transition(
        byte: byte, before: before, after: self.state, depthBefore: depthBefore,
        depthAfter: self.depth, containers: self.containerBits))
  }

  // MARK: A chunk

  mutating func walk(
    chunk: Int, range: Range<Int>, before: W.ParserFields, after: W.ParserFields, calls: [WalkCall]
  ) throws {
    self.chunk = chunk
    self.a = range.lowerBound
    self.b = range.upperBound
    self.i = self.a
    self.view = KernelBytes(self.bytes[range], origin: self.a)
    self.queue = calls[...]

    if before.state != self.state {
      self.statesOK = false
      self.problem("entering: walk holds \(self.state), parser holds \(before.state)")
    }
    self.state = before.state

    self.add(
      kind: "chunk", range: self.a..<self.a, label: "chunk \(chunk + 1)", before: self.state,
      scenes: [
        W.Scene(
          kind: "carry", origin: self.a, verified: true,
          carry: W.Carry(
            fields: before, arriving: range.count, first: chunk == 0,
            last: chunk == self.ranges.count - 1))
      ], check: false)

    while self.i < self.b {
      switch self.state {
      case "value", "firstValue", "afterValue", "key", "firstKey", "afterKey", "done":
        try self.structural()
      case "inString", "inKey", "escape", "unicode":
        self.stringBody(resuming: before, opening: nil)
      case "number": self.numberResume(buffered: before.buffer)
      case "literal": self.literalResume(before)
      default:
        throw WalkthroughRecorder.Failure(description: "the walk cannot resume from \(self.state)")
      }
    }

    if !self.queue.isEmpty {
      self.eventsOK = false
      self.problem("\(self.queue.count) call(s) the walk did not account for: \(self.queue.map(\.method))")
    }
    if after.state != self.state || after.depth != self.depth || after.containers != self.containerBits {
      self.statesOK = false
      self.problem("leaving: walk holds \(self.state)/\(self.depth), parser holds \(after.state)/\(after.depth)")
    }
    if self.state == "inKey" || (after.isKeyToken && (self.state == "escape" || self.state == "unicode")) {
      if after.buffer != self.keyBytes {
        self.contentOK = false
        self.problem("buffered key is \(after.buffer), the walk expected \(self.keyBytes)")
      }
    }
  }

  mutating func finish(calls: [WalkCall], after: W.ParserFields) {
    self.chunk = self.ranges.count
    self.a = self.bytes.count
    self.b = self.bytes.count
    self.i = self.bytes.count
    let before = self.state
    if !calls.isEmpty { self.eventsOK = false }
    if after.state != self.state { self.statesOK = false }
    self.add(
      kind: "finish", range: self.a..<self.a, label: "finish()", before: before, calls: calls,
      check: false)
  }

  // MARK: Structural bytes

  private mutating func structural() throws {
    let at = self.i
    let byte = self.bytes[at]
    let before = self.state
    let depthBefore = self.depth
    let valueState = before == "value" || before == "firstValue"
    let keyState = before == "key" || before == "firstKey"

    if byte <= 0x20 {
      let scan = WalkthroughScenes.whitespace(self.view, from: at - self.a)
      let end = self.a + scan.end
      self.i = end
      self.add(
        kind: "whitespace", range: at..<end, label: self.text(at..<end), before: before,
        scenes: [
          W.Scene(
            kind: "whitespace", origin: self.a, verified: end > at && (end == self.b || self.bytes[end] > 0x20),
            whitespace: scan.scene)
        ])
      return
    }

    switch byte {
    case Self.quote where valueState || keyState:
      self.stringBody(resuming: nil, opening: at)

    case UInt8(ascii: "{") where valueState, UInt8(ascii: "[") where valueState:
      let object = byte == UInt8(ascii: "{")
      let call = self.pop(object ? "beginObject" : "beginArray")
      if object {
        self.containers |= 1 << UInt64(self.depth)
      } else {
        self.containers &= ~(1 << UInt64(self.depth))
      }
      self.depth += 1
      let skipped = call?.disposition == "skip"
      self.state = skipped ? "skipping" : (object ? "firstKey" : "firstValue")
      self.i = at + 1
      self.add(
        kind: "open", range: at..<(at + 1), label: self.text(at..<(at + 1)), before: before,
        calls: call.map { [$0] } ?? [],
        scenes: [self.transition(byte, before: before, depthBefore: depthBefore)])
      if skipped { try self.skipRun() }

    case UInt8(ascii: "}"), UInt8(ascii: "]"):
      let call = self.pop(byte == UInt8(ascii: "}") ? "endObject" : "endArray")
      self.depth -= 1
      self.state = self.depth == 0 ? "done" : "afterValue"
      self.i = at + 1
      self.add(
        kind: "close", range: at..<(at + 1), label: self.text(at..<(at + 1)), before: before,
        calls: call.map { [$0] } ?? [],
        scenes: [self.transition(byte, before: before, depthBefore: depthBefore)])

    case UInt8(ascii: ",") where before == "afterValue":
      self.state = self.topIsObject ? "key" : "value"
      self.i = at + 1
      self.add(
        kind: "separator", range: at..<(at + 1), label: ",", before: before,
        scenes: [self.transition(byte, before: before, depthBefore: depthBefore)])

    case UInt8(ascii: ":") where before == "afterKey":
      self.state = "value"
      self.i = at + 1
      self.add(
        kind: "separator", range: at..<(at + 1), label: ":", before: before,
        scenes: [self.transition(byte, before: before, depthBefore: depthBefore)])

    case UInt8(ascii: "t") where valueState, UInt8(ascii: "f") where valueState,
      UInt8(ascii: "n") where valueState:
      self.literalStart(byte)

    case UInt8(ascii: "-") where valueState, UInt8(ascii: "0")...UInt8(ascii: "9") where valueState:
      self.numberStart()

    default:
      throw WalkthroughRecorder.Failure(
        description: "byte \(byte) at \(at) in state \(before) is not something the walk handles")
    }
  }

  // MARK: Skipped subtrees

  private mutating func skipRun() throws {
    let from = self.i
    let before = self.state
    let run = try WalkthroughScenes.skip(
      self.view, key: self.lastKey, from: from - self.a, startDepth: self.depth,
      containers: self.containers)
    guard run.completed else {
      throw WalkthroughRecorder.Failure(
        description: "the skipped subtree must close inside its chunk for this recording")
    }
    let closesObject = self.topIsObject
    let call = self.pop(closesObject ? "endObject" : "endArray")
    self.depth -= 1
    self.state = self.depth == 0 ? "done" : "afterValue"
    let end = self.a + run.end
    self.i = end
    self.add(
      kind: "skip", range: from..<end, label: self.text(from..<end), before: before,
      calls: call.map { [$0] } ?? [],
      scenes: [W.Scene(kind: "skip", origin: self.a, verified: run.agrees, skip: run.scene)])
  }

  // MARK: Literals

  private mutating func literalStart(_ first: UInt8) {
    let at = self.i
    let before = self.state
    let kind = first == UInt8(ascii: "t") ? 0 : (first == UInt8(ascii: "f") ? 1 : 2)
    let literal = WalkthroughScenes.literals[kind]
    let expected = Array(literal.text.utf8)
    let available = min(self.b - at, expected.count)
    let seen = Array(self.bytes[at..<(at + available)])

    if available == expected.count {
      // One unaligned 32-bit load against a constant, as `consumeStructural` spells it.
      let word = self.view.withBase {
        UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: at - self.a + literal.wordAt, as: UInt32.self))
      }
      let call = self.pop(kind == 2 ? "null" : "boolean")
      self.state = "afterValue"
      self.i = at + expected.count
      self.add(
        kind: "literal", range: at..<self.i, label: literal.text, before: before,
        calls: call.map { [$0] } ?? [],
        scenes: [
          W.Scene(
            kind: "literal", origin: self.a,
            verified: word == literal.word && seen == expected && call?.text == literal.text,
            literal: W.Literal(
              text: literal.text, bytes: seen, whole: true, word: traceHex(UInt64(word), width: 8),
              expected: traceHex(UInt64(literal.word), width: 8), indexBefore: 0,
              indexAfter: expected.count, literalLength: expected.count))
        ])
      return
    }

    self.state = "literal"
    self.i = self.b
    self.add(
      kind: "literal", cut: true, range: at..<self.b, label: self.text(at..<self.b), before: before,
      scenes: [
        W.Scene(
          kind: "literal", origin: self.a, verified: seen == Array(expected[..<available]),
          literal: W.Literal(
            text: literal.text, bytes: seen, whole: false, word: nil, expected: nil, indexBefore: 0,
            indexAfter: available, literalLength: expected.count))
      ])
  }

  private mutating func literalResume(_ fields: W.ParserFields) {
    let at = self.i
    let before = self.state
    let literal = WalkthroughScenes.literals[fields.literalKind]
    let expected = Array(literal.text.utf8)
    let index = fields.literalIndex
    let take = min(expected.count - index, self.b - at)
    let seen = Array(self.bytes[at..<(at + take)])
    let completes = index + take == expected.count
    var calls: [WalkCall] = []
    if completes {
      if let call = self.pop(fields.literalKind == 2 ? "null" : "boolean") { calls.append(call) }
      self.state = "afterValue"
    }
    self.i = at + take
    self.add(
      kind: "literal", cut: !completes, range: at..<self.i, label: self.text(at..<self.i),
      before: before, calls: calls,
      scenes: [
        W.Scene(
          kind: "literal", origin: self.a,
          verified: seen == Array(expected[index..<(index + take)])
            && (!completes || calls.first?.text == literal.text),
          literal: W.Literal(
            text: literal.text, bytes: seen, whole: false, word: nil, expected: nil,
            indexBefore: index, indexAfter: index + take, literalLength: expected.count))
      ])
  }

  // MARK: Numbers

  /// The kernels behind a number the parser emitted: the digit kernel or the grammar walk, then
  /// the conversion the sink ran for the member it stored into.
  private mutating func numberScenes(_ token: KernelBytes, from: Int, end: Int, call: WalkCall?) -> [W.Scene] {
    var scenes: [W.Scene] = []
    guard let call, let info = call.info else { return scenes }
    if WalkthroughScenes.takesShortInteger(token, from: from, end: end) {
      let short = WalkthroughScenes.shortInteger(token, from: from, end: end)
      let expected = short.value.map {
        NumberInfo(magnitude: $0, exponent: 0, digitCount: UInt16(end - from), flags: [])
      }
      scenes.append(
        W.Scene(
          kind: "shortInteger", origin: token.origin, verified: short.agrees && expected == info,
          shortInteger: short.scene))
    } else if let walk = WalkthroughScenes.numberWalk(token, from: from, end: end) {
      scenes.append(
        W.Scene(
          kind: "numberWalk", origin: token.origin, verified: walk.info == info,
          numberWalk: walk.scene))
    } else {
      scenes.append(W.Scene(kind: "numberWalk", origin: token.origin, verified: false))
    }

    if let member = call.wrote, let stored = call.values[member] {
      if member == "score", let value = Double(stored),
        let conversion = WalkthroughScenes.doubleConversion(member: member, info: info, stored: value)
      {
        scenes.append(
          W.Scene(
            kind: "conversion", origin: nil, verified: conversion.agrees,
            conversion: conversion.scene))
      } else if let value = Int(stored) {
        let conversion = WalkthroughScenes.intConversion(member: member, info: info, stored: value)
        scenes.append(
          W.Scene(
            kind: "conversion", origin: nil, verified: conversion.agrees,
            conversion: conversion.scene))
      } else {
        scenes.append(W.Scene(kind: "conversion", origin: nil, verified: false))
      }
    }
    return scenes
  }

  private mutating func numberStart() {
    let at = self.i
    let before = self.state
    let scan = WalkthroughScenes.numberScan(self.view, from: at - self.a)
    let end = self.a + scan.end
    let scanScene = W.Scene(kind: "numberScan", origin: self.a, verified: scan.agrees, numberScan: scan.scene)

    guard end < self.b else {
      // The run reached the chunk's end, so the token may continue: it is buffered whole.
      self.state = "number"
      self.i = self.b
      self.add(
        kind: "number", cut: true, range: at..<self.b, label: self.text(at..<self.b),
        before: before, scenes: [scanScene])
      return
    }

    let call = self.pop("number")
    var scenes = [scanScene]
    if call?.offset != at - self.a || call?.bytes?.count != end - at {
      scenes[0].verified = false
      self.problem("number span \(String(describing: call?.offset)) is not the scan's \(at - self.a)")
    }
    scenes += self.numberScenes(self.view, from: at - self.a, end: scan.end, call: call)
    self.state = "afterValue"
    self.i = end
    // No state check: cut exactly here, the parser could not know the number had ended.
    self.add(
      kind: "number", range: at..<end, label: self.text(at..<end), before: before,
      calls: call.map { [$0] } ?? [], scenes: scenes, check: false)
  }

  private mutating func numberResume(buffered: [UInt8]) {
    let at = self.i
    let before = self.state
    let scan = WalkthroughScenes.numberScan(self.view, from: at - self.a)
    let end = self.a + scan.end
    let scanScene = W.Scene(kind: "numberScan", origin: self.a, verified: scan.agrees, numberScan: scan.scene)

    guard end < self.b else {
      self.i = self.b
      self.add(
        kind: "number", cut: true, range: at..<self.b, label: self.text(at..<self.b),
        before: before, scenes: [scanScene])
      return
    }

    // The token is whole only in the parser's buffer, which is where the kernels read it from.
    let call = self.pop("number")
    let token = buffered + Array(self.bytes[at..<end])
    var scenes = [scanScene]
    if call?.bytes != token || call?.offset != nil {
      scenes[0].verified = false
      self.problem("buffered number is \(String(describing: call?.text)), the walk expected \(token)")
    }
    let tokenBytes = KernelBytes(token, origin: nil)
    scenes += self.numberScenes(tokenBytes, from: 0, end: token.count, call: call)
    self.state = "afterValue"
    self.i = end
    self.add(
      kind: "number", range: at..<end, label: String(decoding: token, as: UTF8.self),
      before: before, calls: call.map { [$0] } ?? [], scenes: scenes, check: false)
  }

  // MARK: Strings and keys

  private struct Part {
    var kind: String
    var cut = false
    var range: Range<Int>
    var label: String
    var before: String
    var after: String
    var scenes: [W.Scene] = []
    /// The decoded content this part hands over in this chunk.
    var decoded: [UInt8] = []
    var calls: [WalkCall] = []
  }

  /// How many bytes the escape whose backslash is at `at` occupies in the document.
  private func escapeExtent(at: Int) -> Int {
    guard at + 1 < self.bytes.count, self.bytes[at + 1] == UInt8(ascii: "u") else { return 2 }
    func hex(_ from: Int) -> Int? {
      guard from + 4 <= self.bytes.count else { return nil }
      return Int(String(decoding: self.bytes[from..<(from + 4)], as: UTF8.self), radix: 16)
    }
    guard let first = hex(at + 2) else { return 6 }
    if first >= 0xD800, first <= 0xDBFF, at + 8 <= self.bytes.count,
      self.bytes[at + 6] == Self.backslash, self.bytes[at + 7] == UInt8(ascii: "u")
    {
      return 12
    }
    return 6
  }

  /// `trimmingIncompleteUTF8`: where emitted content must stop so a sequence the chunk cut is held.
  private func trimmedEnd(from: Int, to: Int) -> Int {
    var index = to - 1
    let lowest = max(from, to - 4)
    while index >= lowest {
      let byte = self.bytes[index]
      if byte < 0x80 { return to }
      if byte >= 0xC0 {
        return to - index >= JSONParser.sequenceLength(byte) ? to : index
      }
      index -= 1
    }
    return to
  }

  /// The state a cut escape leaves, from how many of its bytes the chunk held.
  private func escapeState(consumed: Int, isKey: Bool) -> String {
    switch consumed {
    case 1, 7: "escape"
    case 6: isKey ? "inKey" : "inString"
    default: "unicode"
    }
  }

  /// A string value or key that is not one in-place token: opened here, or resumed from an earlier
  /// chunk. Walks to the closing quote or the chunk's end, whichever is first.
  private mutating func stringBody(resuming: W.ParserFields?, opening: Int?) {
    var parts: [Part] = []
    var closed = false
    let entry = self.state
    var isKey = self.stringIsKey
    var inside = isKey ? "inKey" : "inString"

    if let quoteAt = opening {
      isKey = entry == "key" || entry == "firstKey"
      inside = isKey ? "inKey" : "inString"
      let content = quoteAt + 1
      if content < self.b {
        let run = WalkthroughScenes.stringRun(self.view, from: content - self.a)
        let runEnd = self.a + run.shipped.end
        if runEnd < self.b, self.bytes[runEnd] == Self.quote {
          self.inPlaceToken(isKey: isKey, quoteAt: quoteAt, run: run)
          return
        }
      }
      self.stringIsKey = isKey
      self.keyBytes = []
      self.escapeStart = nil
      parts.append(
        Part(
          kind: "stringOpen", cut: true, range: quoteAt..<content, label: "\"", before: entry,
          after: inside))
      self.i = content
    }

    // A UTF-8 sequence the previous chunk cut: only its continuation bytes are taken here.
    if let fields = resuming, !fields.pendingUTF8.isEmpty, self.escapeStart == nil {
      let needed = JSONParser.sequenceLength(fields.pendingUTF8[0])
      let take = min(needed - fields.pendingUTF8.count, self.b - self.i)
      let sequence = fields.pendingUTF8 + Array(self.bytes[self.i..<(self.i + take)])
      let complete = sequence.count == needed
      parts.append(
        Part(
          kind: "held", cut: !complete, range: self.i..<(self.i + take),
          label: complete ? String(decoding: sequence, as: UTF8.self) : "", before: inside,
          after: inside, decoded: complete ? sequence : []))
      self.i += take
    }

    while self.i < self.b {
      let at = self.i

      if let start = self.escapeStart ?? (self.bytes[at] == Self.backslash ? at : nil) {
        let extent = self.escapeExtent(at: start)
        let end = start + extent
        let source = Array(self.bytes[start..<end])
        let fused = start == at
        guard end <= self.b else {
          // Cut: the per-byte escape states carry it into the next chunk.
          self.escapeStart = start
          let after = self.escapeState(consumed: self.b - start, isKey: isKey)
          parts.append(
            Part(
              kind: "escape", cut: true, range: at..<self.b, label: self.text(at..<self.b),
              before: fused ? inside : self.state, after: after))
          self.state = after
          self.i = self.b
          break
        }
        let escape = WalkthroughScenes.escape(source: source, fused: fused)
        parts.append(
          Part(
            kind: "escape", range: at..<end, label: self.text(start..<end),
            before: fused ? inside : self.state, after: inside,
            scenes: [
              W.Scene(kind: "escape", origin: start, verified: escape != nil, escape: escape?.scene)
            ], decoded: escape?.decoded ?? []))
        self.escapeStart = nil
        self.state = inside
        self.i = end
        continue
      }

      if self.bytes[at] == Self.quote {
        parts.append(
          Part(
            kind: "stringClose", range: at..<(at + 1), label: "\"", before: inside,
            after: isKey ? "afterKey" : "afterValue"))
        self.i = at + 1
        closed = true
        break
      }

      // A run of plain content, scanned to the next quote, backslash or the chunk's end.
      let run = WalkthroughScenes.stringRun(self.view, from: at - self.a)
      let runEnd = self.a + run.shipped.end
      let emitEnd = runEnd == self.b ? self.trimmedEnd(from: at, to: runEnd) : runEnd
      var scenes: [W.Scene] = []
      if emitEnd > at {
        scenes.append(
          W.Scene(
            kind: "stringRun", origin: self.a,
            verified: run.agrees && runEnd > at
              && (runEnd == self.b || self.bytes[runEnd] == Self.quote || self.bytes[runEnd] == Self.backslash),
            stringRun: run.scene))
        if run.shipped.containsNonASCII {
          let utf8 = WalkthroughScenes.utf8(self.view, from: at - self.a, to: emitEnd - self.a)
          scenes.append(W.Scene(kind: "utf8", origin: self.a, verified: utf8.agrees, utf8: utf8.scene))
        }
        parts.append(
          Part(
            kind: "run", range: at..<emitEnd, label: self.text(at..<emitEnd), before: inside,
            after: inside, scenes: scenes, decoded: Array(self.bytes[at..<emitEnd])))
      }
      if emitEnd < runEnd {
        parts.append(
          Part(
            kind: "held", cut: true, range: emitEnd..<runEnd, label: "", before: inside,
            after: inside))
      }
      self.i = runEnd
    }

    self.finishString(parts: &parts, isKey: isKey, closed: closed, inside: inside)
  }

  /// Gives the parts their calls, checks the content they account for against what the parser
  /// delivered, and turns them into steps.
  private mutating func finishString(parts: inout [Part], isKey: Bool, closed: Bool, inside: String) {
    let delivered = parts.flatMap(\.decoded)

    if isKey {
      self.keyBytes += delivered
      if closed, let call = self.pop("key") {
        if call.bytes != self.keyBytes {
          self.contentOK = false
          self.problem("key is \(String(describing: call.text)), the walk decoded \(self.keyBytes)")
        }
        parts[parts.count - 1].calls = [call]
        parts[parts.count - 1].scenes += self.keyScenes(self.keyBytes, call: call, inPlace: false)
        self.lastKey = String(decoding: self.keyBytes, as: UTF8.self)
      }
    } else {
      // Every string call up to and including this token's `stringEnd`, or all that are left.
      var calls: [WalkCall] = []
      while let next = self.queue.first, next.isStringFamily, next.method != "string" {
        calls.append(next)
        self.queue.removeFirst()
        if next.method == "stringEnd" { break }
      }
      let chunks = calls.filter { $0.method == "stringChunk" }
      if chunks.flatMap({ $0.bytes ?? [] }) != delivered {
        self.contentOK = false
        self.problem(
          "string content delivered is \(chunks.map { $0.text ?? "" }), the walk accounted for "
            + String(decoding: delivered, as: UTF8.self))
      }
      if closed != (calls.last?.method == "stringEnd") {
        self.eventsOK = false
        self.problem("string close and stringEnd disagree")
      }

      // A chunk goes to the part whose content completes it: by position when its span is in the
      // caller's buffer, by how much decoded content precedes it when it is in the parser's.
      var ends: [Int] = []
      var total = 0
      for part in parts {
        total += part.decoded.count
        ends.append(total)
      }
      var cursor = 0
      for call in calls {
        var target = 0
        switch call.method {
        case "stringBegin": target = 0
        case "stringEnd": target = parts.count - 1
        default:
          cursor += call.bytes?.count ?? 0
          if let offset = call.offset,
            let index = parts.firstIndex(where: { $0.range.contains(self.a + offset) })
          {
            target = index
          } else {
            target = ends.firstIndex(where: { $0 >= cursor }) ?? parts.count - 1
          }
        }
        if !parts.isEmpty { parts[min(max(target, 0), parts.count - 1)].calls.append(call) }
      }
    }

    for part in parts {
      self.state = part.after
      self.add(
        kind: part.kind, cut: part.cut, range: part.range, label: part.label, before: part.before,
        calls: part.calls, scenes: part.scenes)
    }
    if closed {
      self.state = isKey ? "afterKey" : "afterValue"
      self.keyBytes = []
    } else if parts.isEmpty {
      self.state = inside
    }
  }

  private func keyScenes(_ key: [UInt8], call: WalkCall, inPlace: Bool) -> [W.Scene] {
    guard let top = call.frames.last, top.schema >= 0,
      let table = WalkModel.schemas[top.schema].schema.fields,
      let match = WalkthroughScenes.keyMatch(
        key, table: table, tableIndex: top.schema, inPlace: inPlace, shipped: Int(top.pending))
    else { return [W.Scene(kind: "keyMatch", origin: nil, verified: false)] }
    return [W.Scene(kind: "keyMatch", origin: nil, verified: match.agrees, keyMatch: match.scene)]
  }

  /// A key or string whose closing quote the first scan found: one token, handed over as a
  /// borrow of the caller's own bytes.
  private mutating func inPlaceToken(
    isKey: Bool, quoteAt: Int, run: (scene: W.StringRun, shipped: StreamStringRun, agrees: Bool)
  ) {
    let before = self.state
    let content = quoteAt + 1
    let end = self.a + run.shipped.end
    let call = self.pop(isKey ? "key" : "string")
    let spanOK = call?.offset == content - self.a && call?.bytes?.count == end - content
    var scenes = [
      W.Scene(kind: "stringRun", origin: self.a, verified: run.agrees && spanOK, stringRun: run.scene)
    ]
    if run.shipped.containsNonASCII {
      let utf8 = WalkthroughScenes.utf8(self.view, from: content - self.a, to: end - self.a)
      scenes.append(W.Scene(kind: "utf8", origin: self.a, verified: utf8.agrees, utf8: utf8.scene))
    }
    if isKey, let call {
      scenes += self.keyScenes(Array(self.bytes[content..<end]), call: call, inPlace: true)
      self.lastKey = self.text(content..<end)
    }
    self.state = isKey ? "afterKey" : "afterValue"
    self.i = end + 1
    self.add(
      kind: isKey ? "key" : "string", range: quoteAt..<(end + 1),
      label: self.text(quoteAt..<(end + 1)), before: before, calls: call.map { [$0] } ?? [],
      scenes: scenes)
  }
}
