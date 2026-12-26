import Foundation

@testable import StreamParsingCore

// The value the walkthrough parses into, and the sink that reports what the real one did.
//
// The model is hand-built rather than macro-generated, because the site tool depends on
// `StreamParsingCore` and the macro lives a layer up. What the macro emits is a `[StreamField]`
// and a `StreamSchema` over it, which is what these are: the scalar members are optional, as a
// generated `Partial`'s are, so a member reads `nil` until the parser writes it.

struct WalkUsage {
  var input: Int?
  var output: Int?
}

struct WalkReply {
  var id: Int?
  var model: StreamString?
  var text: StreamString?
  var usage = WalkUsage()
  var score: Double?
  var done: Bool?
}

enum WalkModel {
  static let usageFields: [StreamField] = _streamFields(
    of: WalkUsage.self, prototype: WalkUsage()
  ) { root in
    [
      StreamField(
        key: "in", index: 0, kind: .int, optional: true,
        offset: _streamFieldOffset(&root.pointee.input, in: root)),
      StreamField(
        key: "out", index: 1, kind: .int, optional: true,
        offset: _streamFieldOffset(&root.pointee.output, in: root))
    ]
  }

  static let usage = StreamSchema(shape: .object, fields: Self.usageFields)

  static let replyFields: [StreamField] = _streamFields(
    of: WalkReply.self, prototype: WalkReply()
  ) { root in
    [
      StreamField(
        key: "id", index: 0, kind: .int, optional: true,
        offset: _streamFieldOffset(&root.pointee.id, in: root)),
      StreamField(
        key: "model", index: 1, kind: .streamString, optional: true,
        offset: _streamFieldOffset(&root.pointee.model, in: root)),
      StreamField(
        key: "text", index: 2, kind: .streamString, optional: true,
        offset: _streamFieldOffset(&root.pointee.text, in: root)),
      StreamField(
        key: "usage", index: 3,
        route: _StreamFieldRoute(.container, optional: false, schema: WalkModel.usage),
        offset: _streamFieldOffset(&root.pointee.usage, in: root)),
      StreamField(
        key: "score", index: 4, kind: .double, optional: true,
        offset: _streamFieldOffset(&root.pointee.score, in: root)),
      StreamField(
        key: "done", index: 5, kind: .bool, optional: true,
        offset: _streamFieldOffset(&root.pointee.done, in: root))
    ]
  }

  static let reply = StreamSchema(shape: .object, fields: Self.replyFields)

  /// Schemas by the index the trace names them with.
  static let schemas: [(schema: StreamSchema, name: String, prefix: String)] = [
    (WalkModel.reply, "Reply", ""), (WalkModel.usage, "Usage", "usage.")
  ]

  static func schemaIndex(_ schema: StreamSchema) -> Int {
    Self.schemas.firstIndex { $0.schema === schema } ?? -1
  }

  /// Every leaf member, in declaration order, by the path the trace names it with.
  static let paths = ["id", "model", "text", "usage.in", "usage.out", "score", "done"]

  static func size(of kind: StreamFieldKind) -> Int {
    switch kind {
    case .int: MemoryLayout<Int?>.size
    case .bool: MemoryLayout<Bool?>.size
    case .double: MemoryLayout<Double?>.size
    case .streamString: MemoryLayout<StreamString?>.size
    case .container: MemoryLayout<WalkUsage>.size
    default: 0
    }
  }

  static func members() -> [WalkthroughTrace.Member] {
    var out: [WalkthroughTrace.Member] = []
    for field in Self.replyFields {
      let key = String(decoding: field.key, as: UTF8.self)
      out.append(
        WalkthroughTrace.Member(
          path: key, key: key, kind: WalkthroughScenes.kindName(field.kind),
          offset: Int(field.offset), size: Self.size(of: field.kind), schema: 0, depth: 0))
      guard field.kind == .container else { continue }
      for nested in Self.usageFields {
        let nestedKey = String(decoding: nested.key, as: UTF8.self)
        out.append(
          WalkthroughTrace.Member(
            path: "usage." + nestedKey, key: nestedKey,
            kind: WalkthroughScenes.kindName(nested.kind),
            offset: Int(field.offset) + Int(nested.offset), size: Self.size(of: nested.kind),
            schema: 1, depth: 1))
      }
    }
    return out
  }

  /// The members the parse has written, printed. A member the parser has not reached is absent.
  static func values(_ reply: WalkReply) -> [String: String] {
    var out: [String: String] = [:]
    if let id = reply.id { out["id"] = String(id) }
    if let model = reply.model { out["model"] = String(model) }
    if let text = reply.text { out["text"] = String(text) }
    if let input = reply.usage.input { out["usage.in"] = String(input) }
    if let output = reply.usage.output { out["usage.out"] = String(output) }
    if let score = reply.score { out["score"] = "\(score)" }
    if let done = reply.done { out["done"] = String(done) }
    return out
  }

  static func storage(_ reply: WalkReply) -> WalkthroughTrace.Storage {
    guard let text = reply.text else {
      return WalkthroughTrace.Storage(
        member: "text", inlineCount: 0, blocks: [], tailCount: 0, tailCapacity: 0, utf8Count: 0,
        inline: true)
    }
    return WalkthroughTrace.Storage(
      member: "text", inlineCount: text.usesInlineStorage ? text.inlineCount : 0,
      blocks: (text.tail?.headerPointer.pointee.blocks ?? []).map(\.count),
      tailCount: text.tail?.count ?? 0,
      tailCapacity: text.usesInlineStorage ? 0 : text.tailBlockCapacity,
      utf8Count: text.utf8Count, inline: text.usesInlineStorage)
  }
}

/// One call the parser made, with what the real sink held once it returned.
struct WalkCall {
  var method: String
  var bytes: [UInt8]? = nil
  /// Where the span sits in the chunk that was being parsed, when it points into it.
  var offset: Int? = nil
  var disposition: String? = nil
  var info: NumberInfo? = nil
  var frames: [(schema: Int, pending: Int32)] = []
  var wrote: String? = nil
  var values: [String: String] = [:]
  var storage = WalkthroughTrace.Storage(
    member: "text", inlineCount: 0, blocks: [], tailCount: 0, tailCapacity: 0, utf8Count: 0,
    inline: true)

  var text: String? { self.bytes.map { String(decoding: $0, as: UTF8.self) } }
  var isStringFamily: Bool {
    ["string", "stringBegin", "stringChunk", "stringEnd"].contains(self.method)
  }
}

/// Forwards every call to a real `PartialSink`, then reads the sink's frame stack and the value it
/// is writing straight back out. Nothing is reconstructed.
struct WalkSink: ~Copyable, StreamParseSink {
  var inner: PartialSink
  var root: UnsafeMutablePointer<WalkReply>
  var calls: [WalkCall] = []
  /// The buffer handed to the current `parse` call.
  var base: UnsafeRawPointer?
  var count = 0

  var streamFailure: StreamSinkFailure? { self.inner.streamFailure }

  init(root: UnsafeMutablePointer<WalkReply>) {
    self.inner = PartialSink(root: UnsafeMutableRawPointer(root), schema: WalkModel.reply)
    self.root = root
  }

  mutating func beginObject() -> StreamContainerDisposition {
    let disposition = self.inner.beginObject()
    self.record(WalkCall(method: "beginObject", disposition: Self.name(disposition)))
    return disposition
  }
  mutating func endObject() {
    self.inner.endObject()
    self.record(WalkCall(method: "endObject"))
  }
  mutating func beginArray() -> StreamContainerDisposition {
    let disposition = self.inner.beginArray()
    self.record(WalkCall(method: "beginArray", disposition: Self.name(disposition)))
    return disposition
  }
  mutating func endArray() {
    self.inner.endArray()
    self.record(WalkCall(method: "endArray"))
  }
  mutating func key(_ bytes: Span<UInt8>) {
    let call = self.spanning("key", bytes)
    self.inner.key(bytes)
    self.record(call)
  }
  mutating func string(_ bytes: Span<UInt8>) {
    let call = self.spanning("string", bytes)
    self.inner.string(bytes)
    self.record(call, writes: true)
  }
  mutating func stringBegin() {
    self.inner.stringBegin()
    self.record(WalkCall(method: "stringBegin"), writes: true)
  }
  mutating func stringChunk(_ bytes: Span<UInt8>) {
    let call = self.spanning("stringChunk", bytes)
    self.inner.stringChunk(bytes)
    self.record(call, writes: true)
  }
  mutating func stringEnd() {
    self.inner.stringEnd()
    self.record(WalkCall(method: "stringEnd"), writes: true)
  }
  mutating func number(_ bytes: Span<UInt8>, info: NumberInfo) {
    var call = self.spanning("number", bytes)
    call.info = info
    self.inner.number(bytes, info: info)
    self.record(call, writes: true)
  }
  mutating func boolean(_ value: Bool) {
    self.inner.boolean(value)
    self.record(WalkCall(method: "boolean", bytes: Array((value ? "true" : "false").utf8)), writes: true)
  }
  mutating func null() {
    self.inner.null()
    self.record(WalkCall(method: "null", bytes: Array("null".utf8)), writes: true)
  }
  mutating func commit() { self.inner.commit() }

  private static func name(_ disposition: StreamContainerDisposition) -> String {
    disposition == .stream ? "stream" : "skip"
  }

  private func spanning(_ method: String, _ bytes: Span<UInt8>) -> WalkCall {
    var call = WalkCall(method: method)
    bytes.withUnsafeBufferPointer { buffer in
      call.bytes = Array(buffer)
      guard let base = self.base, let start = buffer.baseAddress else { return }
      let offset = UnsafeRawPointer(start) - base
      if offset >= 0 && offset + buffer.count <= self.count { call.offset = offset }
    }
    return call
  }

  private mutating func record(_ call: WalkCall, writes: Bool = false) {
    var call = call
    call.frames = (0..<self.inner.frameCount).map { index in
      let frame = self.inner.frames[index]
      return (WalkModel.schemaIndex(frame.schema), frame.pendingField)
    }
    if writes, let top = call.frames.last, top.schema >= 0,
      let name = Self.fieldName(WalkModel.schemas[top.schema].schema, at: top.pending)
    {
      call.wrote = WalkModel.schemas[top.schema].prefix + name
    }
    call.values = WalkModel.values(self.root.pointee)
    call.storage = WalkModel.storage(self.root.pointee)
    self.calls.append(call)
  }

  static func fieldName(_ schema: StreamSchema, at index: Int32) -> String? {
    guard index >= 0, let table = schema.fields, Int(index) < table.count else { return nil }
    return WalkthroughScenes.keyText(of: table.entries[Int(index)], in: table)
  }
}
