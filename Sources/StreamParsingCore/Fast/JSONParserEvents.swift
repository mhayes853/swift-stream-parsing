// Tokens go to the sink one call at a time: the batching recorder this replaced lost on every route
// (PROGRESSION.md, "The fusion series: per-token emission lands, the recorder is deleted"). Keep
// the shape of `record`: every layout decision was measured against call sites like it, and a
// constant `kind` folds each to one primitive call.
extension JSONParser {
  // Static and tied to `base`: `@_lifetime(borrow self)` on a body that does not read `self`
  // tripped a SIL ownership verifier crash in `consumeStructuralRun<PartialSink>`.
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

  // The throw is out of line for the reason `fail`'s is.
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

  // Called at the end of every parse call, before an error propagates, and at finish. The check is
  // for a failure the sink only discovers in the commit, from deferred work.
  @inlinable
  @inline(__always)
  mutating func commitSink<Sink: StreamParseSink & ~Copyable>(
    chunkEnd n: Int, into sink: inout Sink
  ) throws(JSONParsingError) {
    sink.commit()
    try self.checkEmission(&sink, at: n)
  }

  // A sink rejection was already thrown at its token and must not be re-checked here. A late one
  // surfacing at the commit is earlier in the document than the grammar error, so it outranks it.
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

  // A finished root scalar rests in `.afterValue` at depth zero, because moving it to `.done` would
  // cost every scalar a compare. What follows it is a second document, so the reason is corrected
  // here, on the error path. Choosing it at the step's failure sites instead cost Canada typed
  // -1.9%. Static over the two fields it reads, as `loneHighSurrogateError` is.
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

  // Two sites pass a `kind` chosen at run time, so the order and raw values are part of the code
  // those sites compile to.
  @usableFromInline
  enum EventKind: UInt8 {
    case beginObject, endObject, beginArray, endArray
    case key, stringBegin, stringChunk, stringEnd
    case number, boolean, null
    // A whole string value, complete in the chunk and escape-free: one call for `stringBegin`,
    // `stringChunk` (omitted when empty) and `stringEnd`. A rejection is taken to be at
    // `stringBegin` and reported at the byte after the opening quote.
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
    // The disposition is advisory, so it may be discarded; a site that can honor a skip uses
    // `recordContainerOpen`.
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
    // Folds away, since no site passes `.number`. It keeps a future caller from getting a
    // default-constructed `NumberInfo`.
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

  // `count` is at most four.
  @inlinable
  @inline(__always)
  mutating func recordInlineChunk<Sink: StreamParseSink & ~Copyable>(
    _ word: UInt64, count: Int, end: Int, into sink: inout Sink
  ) throws(JSONParsingError) {
    let scratch = self.scratchBase
    // The whole word, unconditionally: the high bytes land unread in the reserved scratch, and a
    // `while at < count` loop was 6-7% slower on Twitter escaped.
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

  // A string whose opening quote was the chunk's last byte gets its `stringBegin` at the chunk's
  // end, not the next chunk's start, so a snapshot between the two sees the string opened.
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

  // Out of line: `parse(byte:)`'s inlining is the least stable thing in the parser. The scratch is
  // free because no escape is in flight inside a clean string byte. `parse(byte:)` returns straight
  // after this call, so the chunk's commit lands here.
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
