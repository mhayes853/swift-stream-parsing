// Per-token emission: batching lost on every route (PROGRESSION.md, "The fusion series: per-token
// emission lands, the recorder is deleted").
extension JSONParser {
  // Static and tied to `base`: `@_lifetime(borrow self)` tripped a SIL ownership verifier crash in
  // `consumeStructuralRun<PartialSink>`.
  @inlinable
  @inline(__always)
  @_lifetime(borrow base)
  static func emissionSpan(
    _ base: UnsafeRawPointer, _ start: Int, _ length: Int
  ) -> Span<UInt8> {
    _overrideLifetime(
      Span(
        _unsafeElements: UnsafeBufferPointer(
          start: (base + start).assumingMemoryBound(to: UInt8.self), count: length
        )
      ),
      borrowing: base
    )
  }

  @inlinable
  @inline(__always)
  mutating func checkEmission<Sink: StreamParseSink & ~Copyable>(
    _ sink: inout Sink, at offset: Int
  ) throws(JSONParsingError) {
    if let failure = sink.streamFailure {
      try Self.failSinkRejection(failure, byteOffset: self.consumedByteCount &+ offset)
    }
  }

  @inlinable
  @inline(never)
  static func failSinkRejection(
    _ failure: StreamSinkFailure, byteOffset: Int
  ) throws(JSONParsingError) -> Never {
    throw JSONParsingError(reason: .sinkRejectedToken(failure), byteOffset: byteOffset)
  }

  @inlinable
  @inline(__always)
  mutating func commitSink<Sink: StreamParseSink & ~Copyable>(
    chunkEnd n: Int, into sink: inout Sink
  ) throws(JSONParsingError) {
    sink.commit()
    try self.checkEmission(&sink, at: n)
  }

  // Already-thrown sink rejections pass through; a late commit failure is earlier than the grammar
  // error and replaces it.
  @inlinable
  @inline(__always)
  mutating func commitSink<Sink: StreamParseSink & ~Copyable>(
    chunkEnd n: Int, replacing error: JSONParsingError, into sink: inout Sink
  ) throws(JSONParsingError) -> Never {
    sink.commit()
    if case .sinkRejectedToken = error.reason { throw error }
    try self.checkEmission(&sink, at: n)
    throw Self.documentError(error, state: self.state, depth: self.depth)
  }

  // Root scalars rest in `.afterValue` at depth 0 to avoid a compare per scalar; trailing tokens
  // are reclassified here on the error path (reclassifying at failure sites cost Canada typed -1.9%).
  @inlinable
  @inline(never)
  static func documentError(
    _ error: JSONParsingError, state: State, depth: Int
  ) -> JSONParsingError {
    guard error.reason == .unexpectedToken, state == .afterValue, depth == 0 else {
      return error
    }
    return JSONParsingError(reason: .trailingContent, byteOffset: error.byteOffset)
  }

  @usableFromInline
  enum EventKind: UInt8 {
    case beginObject, endObject, beginArray, endArray
    case key, stringBegin, stringChunk, stringEnd
    case number, boolean, null
    // Whole escape-free string; a rejection reports at the byte after the opening quote (`start`).
    case string
  }

  @inlinable
  @inline(__always)
  mutating func record<Sink: StreamParseSink & ~Copyable>(
    _ kind: EventKind,
    start: Int,
    length: Int,
    end: Int,
    extra: UInt32 = 0,
    base: UnsafeRawPointer,
    into sink: inout Sink
  ) throws(JSONParsingError) {
    switch kind {
    case .beginObject: _ = sink.beginObject()
    case .endObject: sink.endObject()
    case .beginArray: _ = sink.beginArray()
    case .endArray: sink.endArray()
    case .key: sink.key(Self.emissionSpan(base, start, length))
    case .stringBegin: sink.stringBegin()
    case .stringChunk: sink.stringChunk(Self.emissionSpan(base, start, length))
    case .stringEnd: sink.stringEnd()
    case .string: sink.string(Self.emissionSpan(base, start, length))
    case .boolean: sink.boolean(extra != 0)
    case .null: sink.null()
    case .number: preconditionFailure("numbers are recorded through recordNumber")
    }
    try self.checkEmission(&sink, at: kind == .string ? start : end)
  }

  @inlinable
  @inline(__always)
  mutating func recordContainerOpen<Sink: StreamParseSink & ~Copyable>(
    object: Bool, end: Int, into sink: inout Sink
  ) throws(JSONParsingError) -> StreamContainerDisposition {
    let disposition = object ? sink.beginObject() : sink.beginArray()
    try self.checkEmission(&sink, at: end)
    return disposition
  }

  @inlinable
  @inline(__always)
  mutating func recordNumber<Sink: StreamParseSink & ~Copyable>(
    start: Int,
    length: Int,
    end: Int,
    base: UnsafeRawPointer,
    info: NumberInfo,
    into sink: inout Sink
  ) throws(JSONParsingError) {
    sink.number(Self.emissionSpan(base, start, length), info: info)
    try self.checkEmission(&sink, at: end)
  }

  @inlinable
  @inline(__always)
  mutating func recordInlineChunk<Sink: StreamParseSink & ~Copyable>(
    _ word: UInt64, count: Int, end: Int, into sink: inout Sink
  ) throws(JSONParsingError) {
    let scratch = self.scratchBase
    // Unconditional 8-byte store into reserved scratch; a byte loop was 6-7% slower on Twitter escaped.
    UnsafeMutableRawPointer(scratch).storeBytes(of: word, as: UInt64.self)
    sink.stringChunk(Self.scratchSpan(UnsafeRawPointer(scratch), count))
    try self.checkEmission(&sink, at: end)
  }

  @inlinable
  @inline(__always)
  @_lifetime(borrow bytes)
  static func scratchSpan(_ bytes: UnsafeRawPointer, _ count: Int) -> Span<UInt8> {
    _overrideLifetime(
      Span(
        _unsafeElements: UnsafeBufferPointer(
          start: bytes.assumingMemoryBound(to: UInt8.self), count: count
        )
      ),
      borrowing: bytes
    )
  }

  // Flush a trailing `"`'s `stringBegin` at chunk end so between-chunk snapshots see the string open.
  @inlinable
  @inline(__always)
  mutating func settlePendingStringBegin<Sink: StreamParseSink & ~Copyable>(
    base: UnsafeRawPointer, chunkEnd n: Int, into sink: inout Sink
  ) throws(JSONParsingError) {
    if self.stringBeginPending {
      self.stringBeginPending = false
      try self.record(.stringBegin, start: Swift.max(n &- 1, 0), length: 1, end: n, base: base, into: &sink)
    }
  }

  // Out of line to keep `parse(byte:)`'s inlining stable; `scratch` is free on clean ASCII bytes.
  @inlinable
  @inline(never)
  mutating func deliverStringByte<Sink: StreamParseSink & ~Copyable>(
    _ byte: UInt8, into sink: inout Sink
  ) throws(JSONParsingError) {
    let scratch = self.scratchBase
    scratch[0] = byte
    sink.stringChunk(Self.scratchSpan(UnsafeRawPointer(scratch), 1))
    try self.commitSink(chunkEnd: 1, into: &sink)
    self.consumedByteCount &+= 1
  }

}
