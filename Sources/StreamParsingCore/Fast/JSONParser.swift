import StreamParsingShims

// MARK: - Error

/// Why the parser rejected its input, and where.
public struct JSONParsingError: Error, Hashable, Sendable {
  public enum Reason: Hashable, Sendable {
    /// A token the JSON grammar does not allow at this point, or input that ends before a value
    /// does.
    case unexpectedToken
    /// A malformed number token.
    case invalidNumber
    /// A bare word that is not `true`, `false` or `null`, or a literal the input ends in the
    /// middle of.
    case invalidLiteral
    /// A malformed backslash escape in a string.
    case invalidEscape
    /// A byte sequence that is not valid UTF-8, including one the input ends in the middle of.
    case invalidUTF8
    /// A string that the input ends inside of.
    case unterminatedString
    /// An object or array that the input ends inside of.
    case unterminatedContainer
    /// Input after the document's top-level value has finished.
    case trailingContent
    /// Containers nested deeper than the parser allows.
    case depthExceeded
    /// A key or number the parser has to reassemble that does not fit its buffer. See
    /// ``JSONStreamFormat/bufferCapacity``.
    case bufferExhausted
    /// The destination refused a token. The failure says why.
    case sinkRejectedToken(StreamSinkFailure)
  }

  /// What was wrong with the input.
  public var reason: Reason
  /// The byte offset the problem is reported at.
  public var byteOffset: Int

  public init(reason: Reason, byteOffset: Int) {
    self.reason = reason
    self.byteOffset = byteOffset
  }
}

// MARK: - JSONParser

/// An incremental, strict JSON parser that delivers tokens to a ``StreamParseSink``.
///
/// Feed input in any chunking, down to a byte at a time: a token or a multibyte scalar can straddle
/// two calls, and the parser carries what it has seen. Call ``finish(into:)`` when the input ends.
/// ``PartialsStream`` drives one of these into a typed value; use the parser directly, with a sink
/// of your own, to scan JSON without a model.
public struct JSONParser: ~Copyable {
  // Structural states first, `done` last among them, so `isStructural`, asked once per byte, is one
  // unsigned compare. The order also makes each rung of `consumeStructural`'s ladder one.
  @usableFromInline
  enum State: UInt8 {
    case value, firstValue, afterValue, key, firstKey, afterKey, done
    case inString, inKey, escape, unicode, number, literal
    // A sink answered `.skip`: JSONParserSkip.swift scans the subtree, and the string and escape
    // twins carry a skipped string across a chunk boundary. Past `done` so `isStructural` stays one
    // compare.
    case skipping, skippingString, skippingEscape

    @inlinable
    var isStructural: Bool { self.rawValue <= State.done.rawValue }
  }

  @usableFromInline static let maximumDepth = 64

  // Exactly 64 bytes with no padding left. What a new field costs is the size, not a split cache
  // line: it grows the struct `parse`'s prologue copies and shifts the sink after it in
  // `PartialsStream`. Small fields are narrowed, not bit-packed, because packing makes plain stores
  // read-modify-writes and breaks the fused `strh` for the two flags below. PROGRESSION.md,
  // "`JSONParser`'s field order is a cache-line decision".
  @usableFromInline var state = State.value
  // `bufferCount > 0` cannot stand in for this: a key whose first character is an escape has
  // buffered nothing yet.
  @usableFromInline var isKeyToken = false
  @usableFromInline var keyContainsNonASCII = false
  // A string value's opening quote is consumed and its `stringBegin` not yet recorded: the string
  // loop records one whole `string` event if the string completes cleanly, chunks otherwise.
  @usableFromInline var stringBeginPending = false
  @usableFromInline var literalKind: UInt8 = 0
  @usableFromInline var literalIndex: UInt8 = 0
  @usableFromInline var pendingUTF8Count: UInt8 = 0
  @usableFromInline var unicodeRemaining: UInt8 = 0
  // The depth a close must return to for the skip to end. Valid only while `state` is a skipping
  // state; bounded by `maximumDepth`, so a byte.
  @usableFromInline var skipEndDepth: UInt8 = 0
  // `fuseNumberRun`'s indentation prediction, kept across calls: an indented array of arrays enters
  // it once per inner array and would otherwise miss every time (-7.2% raw). Any value is correct;
  // a stale one costs one miss. At offset 9 because a new field any earlier misaligns the literal
  // path's fused halfword store.
  @usableFromInline var numberRunIndent: UInt8 = 0

  // Four hex digits and a surrogate half: sixteen bits each, exactly.
  @usableFromInline var unicodeValue: UInt16 = 0
  @usableFromInline var highSurrogate: UInt16 = 0

  // Offsets 14 and 15, which `bufferCount`'s alignment would otherwise pad: declared after
  // `consumedByteCount` they made the parser 66 bytes.
  @usableFromInline var ownsBuffer: Bool

  #if arch(x86_64)
    // The block walk's switch in bit 0 and this CPU's block classifiers (AVX2, PCLMULQDQ, BMI1,
    // BMI2) in bit 1. One byte, not two `Bool`s: this is the struct's last free byte.
    @usableFromInline var blockPathBits: UInt8 = streamHasAVX2BlockKernels ? 0b11 : 0b01
  #else
    // Off makes the scalar ladder the whole run, the oracle `StructuralBlockWalkTests` holds the
    // block walk to.
    @usableFromInline package var blockWalkEnabled = true
  #endif

  // Split out of `UnsafeMutableBufferPointer` so the capacity sits next to the count the append
  // guard compares it against: one 8-byte load answers both. `init(buffer:)` rejects anything larger.
  @usableFromInline var bufferCount: UInt32 = 0
  @usableFromInline var bufferCapacity: UInt32

  // 1 = object, 0 = array, indexed by depth. Adjacent to `depth` so the run loop's write-back is
  // one `stp` and its entry one `ldp`. Depth past `maximumDepth` is rejected rather than spilled.
  @usableFromInline var containers: UInt64 = 0
  @usableFromInline var depth = 0

  @usableFromInline var bufferBase: UnsafeMutablePointer<UInt8>

  // A UTF-8 sequence straddling a chunk boundary, held little-endian a byte per lane.
  @usableFromInline var pendingUTF8: UInt64 = 0

  @usableFromInline var consumedByteCount = 0

  #if arch(x86_64)
    @inlinable package var blockWalkEnabled: Bool {
      get { self.blockPathBits & 0b01 != 0 }
      set { self.blockPathBits = newValue ? self.blockPathBits | 0b01 : self.blockPathBits & 0b10 }
    }
    @inlinable package var blockKernelsAvailable: Bool { self.blockPathBits & 0b10 != 0 }
  #elseif arch(arm64)
    @inlinable package var blockKernelsAvailable: Bool { true }
  #else
    @inlinable package var blockKernelsAvailable: Bool { false }
  #endif

  /// Creates a parser that owns a buffer for the tokens it has to reassemble: a key or a number
  /// split across two calls, and a key written with escapes. A token that does not fit is rejected
  /// with ``JSONParsingError/Reason/bufferExhausted``.
  ///
  /// - Parameter bufferCapacity: The buffer's capacity in bytes. A smaller request than 64 is raised
  ///   to 64.
  public init(bufferCapacity: Int = 4096) {
    // The capacity is narrowed to `UInt32` below. Compared unsigned because `Int(UInt32.max)`
    // overflows wherever `Int` is 32 bits (wasm32, embedded targets).
    precondition(
      UInt(bufferCapacity) <= UInt(UInt32.max),
      "JSONParser requires a buffer capacity smaller than 4 GB."
    )
    let capacity = Swift.max(bufferCapacity, 64)
    self.bufferBase = .allocate(capacity: capacity &+ Self.scratchByteCount)
    self.bufferCapacity = UInt32(capacity)
    self.ownsBuffer = true
  }

  /// Creates a parser that uses `buffer` instead of allocating one.
  ///
  /// The parser borrows the memory without retaining it: `buffer` must stay allocated and unused by
  /// anything else for as long as the parser is used. Its usable capacity is a little less than its
  /// size, because the parser keeps a scratch area at the end.
  public init(buffer: UnsafeMutableBufferPointer<UInt8>) {
    precondition(
      buffer.count >= Self.minimumBufferByteCount,
      "JSONParser requires a caller-supplied buffer of at least \(Self.minimumBufferByteCount) bytes."
    )
    precondition(
      UInt(buffer.count) <= UInt(UInt32.max),
      "JSONParser requires a caller-supplied buffer smaller than 4 GB."
    )
    self.bufferBase = buffer.baseAddress.unsafelyUnwrapped
    self.bufferCapacity = UInt32(buffer.count &- Self.scratchByteCount)
    self.ownsBuffer = false
  }

  deinit {
    if self.ownsBuffer { self.bufferBase.deallocate() }
  }

  /// Rewinds the parser to its freshly initialized state while keeping its allocation.
  ///
  /// The buffer survives: it is the whole cost of constructing a parser. Legal in any state,
  /// including after a thrown parse.
  public mutating func reset() {
    self.state = .value
    self.containers = 0
    self.depth = 0
    self.bufferCount = 0
    self.unicodeValue = 0
    self.unicodeRemaining = 0
    self.highSurrogate = 0
    self.pendingUTF8 = 0
    self.isKeyToken = false
    self.keyContainsNonASCII = false
    self.stringBeginPending = false
    self.literalKind = 0
    self.literalIndex = 0
    self.skipEndDepth = 0
    self.pendingUTF8Count = 0
    self.consumedByteCount = 0
  }

  /// How many bytes of input the parser has consumed so far.
  public var byteOffset: Int { self.consumedByteCount }

  // MARK: Entry points

  /// Parses the next chunk of input, delivering its tokens to `sink`.
  ///
  /// - Throws: ``JSONParsingError`` for malformed input, including a token the sink refused
  ///   (``JSONParsingError/Reason/sinkRejectedToken(_:)``).
  @inlinable
  public mutating func parse<Sink: StreamParseSink & ~Copyable>(
    _ input: Span<UInt8>,
    into sink: inout Sink
  ) throws(JSONParsingError) {
    try input.withUnsafeBufferPointer { buffer throws(JSONParsingError) in
      try self.parse(buffer, into: &sink)
    }
  }

  /// Parses one byte. The same as `parse(_:into:)` with a one-byte chunk, with a shorter path for the
  /// byte-at-a-time feed.
  @inlinable
  public mutating func parse<Sink: StreamParseSink & ~Copyable>(
    byte: UInt8,
    into sink: inout Sink
  ) throws(JSONParsingError) {
    // Byte-fed input's usual case, an ordinary ASCII byte inside a string value. Every condition is
    // one the dispatcher would otherwise settle, so anything failing falls through unchanged. The
    // order was measured: `state` first, then the byte's own range.
    if self.state == .inString,
      byte &- .asciiSpace < 0x60, byte != .asciiQuote, byte != .asciiBackslash,
      !self.stringBeginPending, self.pendingUTF8Count == 0, self.highSurrogate == 0
    {
      try self.deliverStringByte(byte, into: &sink)
      return
    }
    var scalar = byte
    try withUnsafePointer(to: &scalar) { pointer throws(JSONParsingError) in
      let base = UnsafeRawPointer(pointer)
      var i = 0
      do throws(JSONParsingError) {
        if self.pendingUTF8Count > 0 {
          i = try self.completePendingUTF8(base: base, count: 1, into: &sink)
        }
        while i < 1 {
          i = try self.dispatchOnce(base: base, from: i, to: 1, into: &sink)
        }
      } catch {
        try self.settlePendingStringBegin(base: base, chunkEnd: 1, into: &sink)
        try self.commitSink(chunkEnd: 1, replacing: error, into: &sink)
      }
      // The byte's pointer does not outlive this closure, so the commit lands before it dies.
      try self.settlePendingStringBegin(base: base, chunkEnd: 1, into: &sink)
      try self.commitSink(chunkEnd: 1, into: &sink)
      self.consumedByteCount &+= 1
    }
  }

  /// Parses the next chunk of input held behind a pointer. Otherwise the same as the `Span` form.
  ///
  /// The buffer only has to stay valid for the call: the sink's spans borrow it and are not valid
  /// afterwards.
  @inlinable
  public mutating func parse<Sink: StreamParseSink & ~Copyable>(
    _ input: UnsafeBufferPointer<UInt8>,
    into sink: inout Sink
  ) throws(JSONParsingError) {
    guard let start = input.baseAddress, !input.isEmpty else { return }
    let base = UnsafeRawPointer(start)
    let n = input.count
    do throws(JSONParsingError) {
      try self.parseDispatching(base: base, count: n, into: &sink)
    } catch {
      // The commit lands before the error propagates: everything ahead of the error is the sink's,
      // and a deferring sink's late rejection is earlier in the document and is what gets reported.
      try self.settlePendingStringBegin(base: base, chunkEnd: n, into: &sink)
      try self.commitSink(chunkEnd: n, replacing: error, into: &sink)
    }
    try self.settlePendingStringBegin(base: base, chunkEnd: n, into: &sink)
    try self.commitSink(chunkEnd: n, into: &sink)
    self.consumedByteCount &+= n
  }

  // Split out only so `parse` can wrap it in the flush-on-error handler, and forced inline so the
  // split does not change `parse`'s layout.
  @inlinable
  @inline(__always)
  mutating func parseDispatching<Sink: StreamParseSink & ~Copyable>(
    base: UnsafeRawPointer, count n: Int, into sink: inout Sink
  ) throws(JSONParsingError) {
    var i = 0
    if self.pendingUTF8Count > 0 {
      i = try self.completePendingUTF8(base: base, count: n, into: &sink)
    }

    while i < n {
      i = try self.dispatchOnce(base: base, from: i, to: n, into: &sink)
    }
  }

  // Forced inline: with plain `@inlinable` the bulk loop calls out once per iteration.
  @inlinable
  @inline(__always)
  mutating func dispatchOnce<Sink: StreamParseSink & ~Copyable>(
    base: UnsafeRawPointer,
    from: Int,
    to n: Int,
    into sink: inout Sink
  ) throws(JSONParsingError) -> Int {
    var i = from
    switch self.state {
    case .value, .firstValue, .afterValue, .key, .firstKey, .afterKey, .done:
      i = try self.consumeStructuralRun(base: base, from: i, to: n, into: &sink)
    case .inString:
      i = try self.consumeStringRun(base: base, from: i, to: n, into: &sink)
    case .inKey:
      i = try self.consumeKeyRun(base: base, from: i, to: n, into: &sink)
    case .escape:
      let byte = base.load(fromByteOffset: i, as: UInt8.self)
      i &+= 1
      try self.consumeEscape(byte, at: i, into: &sink)
    case .unicode:
      let byte = base.load(fromByteOffset: i, as: UInt8.self)
      i &+= 1
      try self.consumeUnicodeDigit(byte, at: i, into: &sink)
    case .number:
      i = try self.consumeNumber(base: base, from: i, to: n, into: &sink)
    case .literal:
      i = try self.consumeLiteral(base: base, from: i, to: n, into: &sink)
    case .skipping, .skippingString, .skippingEscape:
      i = try self.consumeSkipRun(base: base, from: i, to: n, into: &sink)
    }
    return i
  }

  /// Declares the end of input: delivers a number the input ended in, and checks that the document
  /// is complete.
  ///
  /// - Throws: ``JSONParsingError``, such as `unterminatedContainer` or `unterminatedString`, when
  ///   the input stopped before the document did.
  @inlinable
  public mutating func finish<Sink: StreamParseSink & ~Copyable>(
    into sink: inout Sink
  ) throws(JSONParsingError) {
    switch self.state {
    case .number:
      try self.emitBufferedNumber(into: &sink, reportAt: 0)
      self.state = .done
    case .value, .firstValue, .key, .firstKey, .afterKey:
      throw self.error(.unexpectedToken, at: 0)
    case .inString, .inKey, .escape, .unicode, .skippingString, .skippingEscape:
      throw self.error(.unterminatedString, at: 0)
    case .literal:
      throw self.error(.invalidLiteral, at: 0)
    case .skipping:
      throw self.error(.unterminatedContainer, at: 0)
    case .afterValue, .done:
      break
    }
    // The commit precedes the structural checks, which deliver nothing new. `.number` above moves
    // to `.done` *before* these can throw, so a second `finish()` after a caught
    // `unterminatedContainer` raises again rather than re-emitting.
    try self.commitSink(chunkEnd: 0, into: &sink)
    if self.depth > 0 { throw self.error(.unterminatedContainer, at: 0) }
    if self.pendingUTF8Count > 0 { throw self.error(.invalidUTF8, at: 0) }
  }

  // MARK: Structural

  // Two copies of the loop (`blocks` is a literal at both sites) with a `@_transparent` body: one
  // shared loop cost Mesh -7.3% and an `@inline(__always)` body -4.0%. PROGRESSION.md, "Two copies
  // of the structural run, and why the body must be `@_transparent`".
  @inlinable
  @inline(never)
  mutating func consumeStructuralRun<Sink: StreamParseSink & ~Copyable>(
    base: UnsafeRawPointer,
    from: Int,
    to: Int,
    into sink: inout Sink
  ) throws(JSONParsingError) -> Int {
    #if arch(arm64)
      // The size test first: a byte-fed or sub-block chunk then pays one compare, not two field
      // loads.
      if to &- from >= 64, self.blockWalkEnabled {
        return try self.structuralRun(base: base, from: from, to: to, blocks: true, into: &sink)
      }
    #elseif arch(x86_64)
      // A call, not a second inlined body: both inlined moved `self` out of `r14` and cost
      // `Mesh - bulk` -7.8% against -2.5%. `0b11` asks both bits in one compare: the switch is on
      // and the CPU has the kernels.
      if to &- from >= 64, self.blockPathBits == 0b11 {
        return try self.consumeStructuralRunBlocks(base: base, from: from, to: to, into: &sink)
      }
    #endif
    return try self.structuralRun(base: base, from: from, to: to, blocks: false, into: &sink)
  }

  #if arch(x86_64)
    @inlinable
    @inline(never)
    mutating func consumeStructuralRunBlocks<Sink: StreamParseSink & ~Copyable>(
      base: UnsafeRawPointer,
      from: Int,
      to: Int,
      into sink: inout Sink
    ) throws(JSONParsingError) -> Int {
      try self.structuralRun(base: base, from: from, to: to, blocks: true, into: &sink)
    }
  #endif

  // A computed constant: a `static let` reaches the hot loop through its lazy addressor call.
  @inlinable
  @inline(__always)
  static var signalBitmap: UInt64 { streamWhitespaceBitmap | (1 &<< UInt64(UInt8.asciiQuote)) }

  // `byte` is <= space here, so its masking shift is exact. `next` may alias, bytes >= 64 shifting
  // modulo 64, and a guard would cost two instructions per visit. None is needed: no alias can
  // validly follow whitespace outside a string, so a false signal only sends the walk a block it
  // hands straight back.
  @inlinable
  @inline(__always)
  static func signalsBlockWalk(_ byte: UInt8, _ next: UInt8) -> Bool {
    (streamWhitespaceBitmap &>> UInt64(byte)) & (signalBitmap &>> UInt64(next)) & 1 != 0
  }

  #if arch(arm64) || arch(x86_64)
    // State crosses in the parser's fields: handing the walk the ladder's own locals `inout` makes
    // them address-taken, and their stores land in the run's entry block, on every byte-fed call
    // (Mesh -7.3%). Returns the first byte the ladder should look at, which is never whitespace:
    // the ladder dispatches it without re-testing the signal, so a block the walk hands straight
    // back cannot bounce between the two.
    @inlinable
    @inline(never)
    mutating func structuralBlocksFromLadder<Sink: StreamParseSink & ~Copyable>(
      base: UnsafeRawPointer,
      from: Int,
      to: Int,
      into sink: inout Sink
    ) throws(JSONParsingError) -> Int {
      var state = self.state
      var depth = self.depth
      var containers = self.containers
      defer {
        self.state = state
        self.depth = depth
        self.containers = containers
      }
      let end = try self.consumeStructuralBlocks(
        base: base, from: from, to: to, state: &state, depth: &depth, containers: &containers,
        into: &sink
      )
      guard state.isStructural else { return end }
      return streamWhitespaceEnd(base: base, from: end, to: to)
    }
  #endif

  @_transparent
  @usableFromInline
  mutating func structuralRun<Sink: StreamParseSink & ~Copyable>(
    base: UnsafeRawPointer,
    from: Int,
    to: Int,
    blocks: Bool,
    into sink: inout Sink
  ) throws(JSONParsingError) -> Int {
    var i = from
    var state = self.state
    var depth = self.depth
    var containers = self.containers
    defer {
      self.state = state
      self.depth = depth
      self.containers = containers
    }
    while i < to {
      // Spelled ahead of the scan so the signal sits behind it: a token with no whitespace in front
      // of it, every token of a minified document, pays nothing.
      var byte = base.load(fromByteOffset: i, as: UInt8.self)
      if byte <= .asciiSpace {
        #if arch(arm64) || arch(x86_64)
          // Whitespace followed by more whitespace (indentation) or by a quote starts the two scans
          // the block walk replaces. A lone space before a number does not: Mesh, made of those,
          // runs 10.6% slower typed in the walk. PROGRESSION.md, "When the walk runs: a signal in
          // the ladder, a verdict per block".
          //
          // Exact whitespace, not `<= space`: a stray control byte must reach the ladder's error
          // arm, and the walk hands such a block straight back, so signalling on it would loop.
          //
          // Do not leave this loop through a second exit to reach the walk (an early `return` cost
          // the typed rows that never signal 2-3%, `i = ~i; break` 5-6%), and do not read the
          // signal off the scan's results (Canada raw -7.1%).
          if blocks, i &+ 64 <= to,
            Self.signalsBlockWalk(byte, base.load(fromByteOffset: i &+ 1, as: UInt8.self))
          {
            self.state = state
            self.depth = depth
            self.containers = containers
            do throws(JSONParsingError) {
              i = try self.structuralBlocksFromLadder(base: base, from: i, to: to, into: &sink)
            } catch {
              // The walk wrote the fields back; this loop's `defer` must not undo that.
              state = self.state
              depth = self.depth
              containers = self.containers
              throw error
            }
            state = self.state
            depth = self.depth
            containers = self.containers
            if i == to || !state.isStructural { break }
            byte = base.load(fromByteOffset: i, as: UInt8.self)
          } else {
            let scanned = streamWhitespaceEndByte(base: base, from: i, to: to)
            i = scanned.end
            if i == to { break }
            byte = scanned.byte
          }
        #else
          let scanned = streamWhitespaceEndByte(base: base, from: i, to: to)
          i = scanned.end
          if i == to { break }
          byte = scanned.byte
        #endif
      }
      i &+= 1
      // A number is the one token whose first byte belongs to the token itself, so the run ends
      // and the byte is handed back for `.number` to re-read.
      if try self.consumeStructural(
        byte, base: base, cursor: &i, to: to, state: &state, depth: &depth,
        containers: &containers, into: &sink
      ) {
        i &-= 1
        break
      }
      if !state.isStructural { break }
    }
    return i
  }

  @inlinable
  @_transparent
  mutating func consumeStructural<Sink: StreamParseSink & ~Copyable>(
    _ byte: UInt8,
    base: UnsafeRawPointer,
    cursor: inout Int,
    to: Int,
    state: inout State,
    depth: inout Int,
    containers: inout UInt64,
    into sink: inout Sink
  ) throws(JSONParsingError) -> Bool {
    let at = cursor &- 1
    // A ladder over the raw value, not a `switch`, which lowers to a jump table and an indirect
    // branch per structural byte. The `State` order makes each rung one unsigned compare.
    let raw = state.rawValue
    // A quote is taken once, ahead of the ladder, so keys and string values share one copy of the
    // string scanner, the largest thing inlined into this function.
    if byte == .asciiQuote, raw <= State.firstKey.rawValue, raw != State.afterValue.rawValue {
      let run = streamStringRun(base: base, from: cursor, to: to)
      let closed = run.end < to && base.load(fromByteOffset: run.end, as: UInt8.self) == .asciiQuote
      // A key with an escape, or a token the chunk cuts, is rescanned whole by the per-byte path.
      // Handing the scanned prefix on instead cost `Pretty printed users` 3-7%.
      if raw <= State.firstValue.rawValue {
        self.isKeyToken = false
        guard closed else {
          // The scan stopped inside the chunk, so the byte is a backslash, or a control byte, which
          // is the same error either way. `self.state` carries the verdict back.
          if run.end < to {
            cursor = try self.consumeEscapedStringInRun(
              base: base, quoteAt: at, from: cursor, to: to, run: run, into: &sink
            )
            state = self.state
            return false
          }
          self.stringBeginPending = true
          state = .inString
          return false
        }
        do throws(JSONParsingError) {
          try self.validateUTF8IfNeeded(
            base: base, from: cursor, to: run.end, containsNonASCII: run.containsNonASCII,
            reportAt: nil
          )
        } catch {
          // `stringBegin` precedes the error on the call-per-event path; keep that order.
          try self.record(.stringBegin, start: at, length: 1, end: cursor, base: base, into: &sink)
          try Self.fail(error)
        }
        try self.record(.string, start: cursor, length: run.end &- cursor, end: run.end &+ 1, base: base, into: &sink)
        cursor = run.end &+ 1
        state = .afterValue
        return false
      }
      guard closed else {
        self.isKeyToken = true
        self.bufferCount = 0
        self.keyContainsNonASCII = false
        state = .inKey
        return false
      }
      try self.emitKeyInPlace(
        base: base, from: cursor, to: run.end, containsNonASCII: run.containsNonASCII, into: &sink
      )
      cursor = run.end &+ 1
      state = .afterKey
      return false
    }
    if raw <= State.firstValue.rawValue {
      switch byte {
      case .asciiObjectStart:
        let disposition = try self.recordContainerOpen(object: true, end: cursor, into: &sink)
        guard depth < Self.maximumDepth else { try Self.fail(.depthExceeded, byteOffset: self.consumedByteCount &+ at) }
        Self.pushContainer(object: true, depth: &depth, containers: &containers)
        // For a constant-`.stream` sink the branch folds away.
        if disposition != .stream {
          self.skipEndDepth = UInt8(truncatingIfNeeded: depth &- 1)
          state = .skipping
        } else {
          state = .firstKey
        }
      case .asciiArrayStart:
        let disposition = try self.recordContainerOpen(object: false, end: cursor, into: &sink)
        guard depth < Self.maximumDepth else { try Self.fail(.depthExceeded, byteOffset: self.consumedByteCount &+ at) }
        Self.pushContainer(object: false, depth: &depth, containers: &containers)
        if disposition != .stream {
          self.skipEndDepth = UInt8(truncatingIfNeeded: depth &- 1)
          state = .skipping
        } else {
          state = .firstValue
        }
      case .asciiArrayEnd:
        guard state == .firstValue, !Self.topIsObject(depth: depth, containers: containers) else {
          try Self.fail(.unexpectedToken, byteOffset: self.consumedByteCount &+ at)
        }
        try self.record(.endArray, start: at, length: 1, end: cursor, base: base, into: &sink)
        depth &-= 1
        state = depth == 0 ? .done : .afterValue
      // `"` was taken ahead of the ladder.
      case .asciiLowerT:
        // One little-endian word compare, so the run carries on to the comma. `.literal` is for a
        // literal the chunk cuts, which is every byte-fed one.
        if to &- at >= 4,
          UInt32(littleEndian: base.loadUnaligned(fromByteOffset: at, as: UInt32.self))
            == 0x6575_7274
        {
          try self.record(.boolean, start: at, length: 4, end: at &+ 4, extra: 1, base: base, into: &sink)
          cursor = at &+ 4
          state = .afterValue
          return false
        }
        self.startLiteral(kind: 0)
        state = .literal
      case .asciiLowerF:
        if to &- at >= 5,
          UInt32(littleEndian: base.loadUnaligned(fromByteOffset: at &+ 1, as: UInt32.self))
            == 0x6573_6c61
        {
          try self.record(.boolean, start: at, length: 5, end: at &+ 5, base: base, into: &sink)
          cursor = at &+ 5
          state = .afterValue
          return false
        }
        self.startLiteral(kind: 1)
        state = .literal
      case .asciiLowerN:
        if to &- at >= 4,
          UInt32(littleEndian: base.loadUnaligned(fromByteOffset: at, as: UInt32.self))
            == 0x6c6c_756e
        {
          try self.record(.null, start: at, length: 4, end: at &+ 4, base: base, into: &sink)
          cursor = at &+ 4
          state = .afterValue
          return false
        }
        self.startLiteral(kind: 2)
        state = .literal
      case .asciiDash, .asciiZero ... .asciiNine:
        // `bufferCount` is zero here: the buffer only holds a token a previous chunk cut, and such
        // a token resumes from `.number`.
        let end = streamNumberRunEnd(base: base, from: at, to: to)
        guard end < to else {
          // The token may continue in the next chunk, so the per-byte path buffers it whole.
          self.resetNumber()
          state = .number
          return true
        }
        try self.emitNumber(base: base, from: at, to: end, into: &sink, reportAt: end)
        if depth > 0, end &+ 1 < to,
          base.load(fromByteOffset: end, as: UInt8.self) == .asciiComma,
          !Self.topIsObject(depth: depth, containers: containers)
        {
          let resume = try self.fuseNumberRun(base: base, comma: end, to: to, into: &sink)
          guard resume >= 0 else {
            // A number the chunk cut, from its first byte: `.number` re-reads it.
            state = .number
            cursor = ~resume &+ 1
            return true
          }
          cursor = resume
          state = .afterValue
          return false
        }
        cursor = end
        state = .afterValue
        return false
      default:
        try Self.fail(.unexpectedToken, byteOffset: self.consumedByteCount &+ at)
      }

    } else if raw == State.afterValue.rawValue {
      switch byte {
      case .asciiComma:
        guard depth > 0 else { try Self.fail(.unexpectedToken, byteOffset: self.consumedByteCount &+ at) }
        state = Self.topIsObject(depth: depth, containers: containers) ? .key : .value
      case .asciiArrayEnd:
        guard depth > 0, !Self.topIsObject(depth: depth, containers: containers) else {
          try Self.fail(.unexpectedToken, byteOffset: self.consumedByteCount &+ at)
        }
        try self.record(.endArray, start: at, length: 1, end: cursor, base: base, into: &sink)
        depth &-= 1
        state = depth == 0 ? .done : .afterValue
      case .asciiObjectEnd:
        guard Self.topIsObject(depth: depth, containers: containers) else {
          try Self.fail(.unexpectedToken, byteOffset: self.consumedByteCount &+ at)
        }
        try self.record(.endObject, start: at, length: 1, end: cursor, base: base, into: &sink)
        depth &-= 1
        state = depth == 0 ? .done : .afterValue
      default:
        try Self.fail(.unexpectedToken, byteOffset: self.consumedByteCount &+ at)
      }

    } else if raw <= State.firstKey.rawValue {
      switch byte {
      case .asciiObjectEnd:
        guard state == .firstKey, Self.topIsObject(depth: depth, containers: containers) else {
          try Self.fail(.unexpectedToken, byteOffset: self.consumedByteCount &+ at)
        }
        try self.record(.endObject, start: at, length: 1, end: cursor, base: base, into: &sink)
        depth &-= 1
        state = depth == 0 ? .done : .afterValue
      default:
        try Self.fail(.unexpectedToken, byteOffset: self.consumedByteCount &+ at)
      }

    } else if raw == State.afterKey.rawValue {
      guard byte == .asciiColon else { try Self.fail(.unexpectedToken, byteOffset: self.consumedByteCount &+ at) }
      state = .value
    } else if raw == State.done.rawValue {
      try Self.fail(.trailingContent, byteOffset: self.consumedByteCount &+ at)
    } else {
      try Self.fail(.unexpectedToken, byteOffset: self.consumedByteCount &+ at)
    }
    return false
  }

  // Takes the rest of an array's numbers without going back through the ladder or the block walk's
  // mask loop: an indented array cost the walk 274 instructions a number against 196 here. Anything
  // but a number falls out at the comma. Nothing here opens or closes a container, so `depth` and
  // `containers` stay the caller's, and a sink rejection throws inside `emitNumber`, so the loop
  // never runs past it.
  //
  // Out of line, and entered only at an array's comma: inside the ladder's number arm it
  // reallocated the whole structural run and cost the rows that never reach it (byte-fed numbers
  // -1.6..-3.0%). PROGRESSION.md, "Landed: `fuseNumberRun`, an array's numbers taken without the
  // ladder".
  //
  // `comma` is the `,` after an emitted number, with a byte after it in the chunk. Returns where
  // the ladder resumes in `.afterValue` (the comma itself when nothing was taken), or `~start` for
  // a number the chunk cuts, reset for `.number` to buffer it from its first byte.
  @inlinable
  @inline(never)
  mutating func fuseNumberRun<Sink: StreamParseSink & ~Copyable>(
    base: UnsafeRawPointer,
    comma: Int,
    to: Int,
    into sink: inout Sink
  ) throws(JSONParsingError) -> Int {
    var comma = comma
    var indent = Int(self.numberRunIndent)
    while true {
      var start = comma &+ 1
      var byte = base.load(fromByteOffset: start, as: UInt8.self)
      if byte == .asciiSpace, start &+ 1 < to {
        start &+= 1
        byte = base.load(fromByteOffset: start, as: UInt8.self)
      }
      if byte <= .asciiSpace {
        // The spaces after an indented array's newline are counted in one 8-byte load, but the
        // count only *checks* the prediction: taking the next number's address from it put the load
        // on the scan's critical path, 7 cycles a number. A miss takes the scanner, which the
        // compiler cannot fold into the hit.
        //
        // A count of eight means *at least* eight, so a hit on it can land inside the run, where
        // the whitespace check below finishes it. Only exact spaces count, so a control byte in the
        // run is never skipped. `<`, not `<=`: a hit moves `start` up to `start + 9`, which must
        // still be in the chunk.
        if byte == .asciiLineFeed, start &+ 9 < to {
          let word = UInt64(
            littleEndian: base.loadUnaligned(fromByteOffset: start &+ 1, as: UInt64.self)
          )
          let spaces = (word ^ 0x2020_2020_2020_2020).trailingZeroBitCount &>> 3
          if _fastPath(spaces == indent) {
            start &+= 1 &+ indent
          } else {
            indent = spaces
            self.numberRunIndent = UInt8(truncatingIfNeeded: spaces)
            start = streamWhitespaceEnd(base: base, from: start, to: to)
            guard start < to else { return comma }
          }
          byte = base.load(fromByteOffset: start, as: UInt8.self)
        }
        if byte <= .asciiSpace {
          start = streamWhitespaceEnd(base: base, from: start, to: to)
          guard start < to else { return comma }
          byte = base.load(fromByteOffset: start, as: UInt8.self)
        }
      }
      guard byte == .asciiDash || byte &- .asciiZero < 10 else { return comma }
      let end = streamNumberRunEnd(base: base, from: start, to: to)
      guard end < to else {
        self.resetNumber()
        return ~start
      }
      try self.emitNumber(base: base, from: start, to: end, into: &sink, reportAt: end)
      guard end &+ 1 < to, base.load(fromByteOffset: end, as: UInt8.self) == .asciiComma else {
        return end
      }
      comma = end
    }
  }

  // Takes the `,` after a value and the next value's first byte, sparing that member a
  // `consumeStructuralRun` call. Arrays too: objects only cost Canada -3.8%. The value's rejection
  // must be thrown before this runs: a fusion that ran first moved the failure offset onto the next
  // token (`[1,2]` refusing numbers reported byte 3 for the `1`).
  @inlinable
  @inline(__always)
  mutating func fuseAfterValue<Sink: StreamParseSink & ~Copyable>(
    base: UnsafeRawPointer, from: Int, to: Int, into sink: inout Sink
  ) throws(JSONParsingError) -> Int {
    guard self.depth > 0, from < to,
      base.load(fromByteOffset: from, as: UInt8.self) == .asciiComma
    else {
      return from
    }
    let next = streamWhitespaceEnd(base: base, from: from &+ 1, to: to)
    guard next < to else { return from }
    let byte = base.load(fromByteOffset: next, as: UInt8.self)

    if self.topIsObject {
      // The quote is left for the structural run, which reads the key in place; entering `.inKey`
      // here would send the key through the buffered path.
      guard byte == .asciiQuote else { return from }
      self.state = .key
      return next
    }

    switch byte {
    case .asciiQuote:
      self.isKeyToken = false
      self.stringBeginPending = true
      self.state = .inString
      return next &+ 1
    case .asciiDash, .asciiZero ... .asciiNine:
      self.resetNumber()
      self.state = .number
      return next
    default:
      return from
    }
  }

  // MARK: Strings

  // String values only. This is the byte-fed path's per-byte call, so one more live value is a
  // spill on every call.
  @inlinable
  mutating func consumeStringRun<Sink: StreamParseSink & ~Copyable>(
    base: UnsafeRawPointer,
    from: Int,
    to: Int,
    into sink: inout Sink
  ) throws(JSONParsingError) -> Int {
    let i = from
    let run = streamStringRun(base: base, from: i, to: to)
    if self.stringBeginPending {
      self.stringBeginPending = false
      if run.end < to, base.load(fromByteOffset: run.end, as: UInt8.self) == .asciiQuote {
        do throws(JSONParsingError) {
          try self.validateUTF8IfNeeded(
            base: base, from: i, to: run.end, containsNonASCII: run.containsNonASCII,
            reportAt: nil
          )
        } catch {
          try self.record(.stringBegin, start: Swift.max(i &- 1, 0), length: 1, end: i, base: base, into: &sink)
          throw error
        }
        try self.record(.string, start: i, length: run.end &- i, end: run.end &+ 1, base: base, into: &sink)
        self.state = .afterValue
        return try self.fuseAfterValue(base: base, from: run.end &+ 1, to: to, into: &sink)
      }
      // The quote may be in the previous chunk, hence the `max`.
      try self.record(.stringBegin, start: Swift.max(i &- 1, 0), length: 1, end: i, base: base, into: &sink)
    }
    return try self.stringRunBody(base: base, from: i, to: to, run: run, into: &sink)
  }

  // Split out of `consumeStringRun` so the structural run can enter it with a scan it already paid
  // for, and forced inline so the split costs `consumeStringRun` nothing.
  @inlinable
  @inline(__always)
  mutating func stringRunBody<Sink: StreamParseSink & ~Copyable>(
    base: UnsafeRawPointer,
    from: Int,
    to: Int,
    run: StreamStringRun,
    into sink: inout Sink
  ) throws(JSONParsingError) -> Int {
    var i = from
    let end = run.end

    if end > i {
      if self.highSurrogate != 0 {
        throw Self.loneHighSurrogateError(byteOffset: self.consumedByteCount &+ i)
      }
      let emitEnd = end == to ? try self.trimmingIncompleteUTF8(base: base, from: i, to: end) : end
      if emitEnd > i {
        try self.validateUTF8IfNeeded(
          base: base,
          from: i,
          to: emitEnd,
          containsNonASCII: run.containsNonASCII,
          reportAt: nil
        )
        try self.record(.stringChunk, start: i, length: emitEnd &- i, end: emitEnd, base: base, into: &sink)
      }
      if emitEnd < end {
        try self.holdPendingUTF8(base: base, from: emitEnd, to: end)
      }
      i = end
    }

    guard i < to else { return i }

    let byte = base.load(fromByteOffset: i, as: UInt8.self)
    let byteAt = i
    i &+= 1
    if byte == .asciiQuote {
      if self.highSurrogate != 0 {
        throw Self.loneHighSurrogateError(byteOffset: self.consumedByteCount &+ byteAt)
      }
      try self.record(.stringEnd, start: byteAt, length: 1, end: i, base: base, into: &sink)
      self.state = .afterValue
      return try self.fuseAfterValue(base: base, from: i, to: to, into: &sink)
    } else if byte == .asciiBackslash {
      // Out of line: the decode, the surrogate handling and the buffer bookkeeping would grow this
      // function, which cannot afford it. A backslash that is the chunk's last byte is answered
      // here, because the call cost `Twitter escaped - byte by byte` -1.6%. Nothing is buffered yet
      // on this edge.
      guard i < to else {
        self.state = .escape
        return i
      }
      return try self.coalescedEscapedStringTail(base: base, from: i, to: to, into: &sink)
    } else {
      throw self.error(.unterminatedString, at: byteAt)
    }
  }

  // A string value from its first escape on, coalesced into the parser's buffer and handed over per
  // buffer-full; every non-throwing exit must flush. Out of line: inside `stringRunBody` it cost
  // raw LLM -52%. `coalescing` is a literal at every call because a runtime flag cost byte-fed LLM
  // -4.9%. PROGRESSION.md, "Coalescing escaped string content".
  @inlinable
  @inline(never)
  mutating func coalescedEscapedStringTail<Sink: StreamParseSink & ~Copyable>(
    base: UnsafeRawPointer, from: Int, to: Int, into sink: inout Sink
  ) throws(JSONParsingError) -> Int {
    var i = from
    // A decode that cannot fuse has emitted nothing, so the per-byte states can take the escape
    // whole.
    guard
      let fused = try self.fusedEscapeEnd(
        base: base, from: i, to: to, coalescing: true, into: &sink
      )
    else {
      self.state = .escape
      return i
    }
    i = fused
    // Spelled per architecture: on arm64, asking the constant `blockKernelsAvailable` here changes
    // what the optimizer inlines and merges across the whole parser.
    #if arch(arm64)
      var blockwise = true
    #elseif arch(x86_64)
      var blockwise = self.blockKernelsAvailable
    #endif
    while true {
      #if arch(arm64) || arch(x86_64)
        // The loop below takes what the block path leaves, and turns it back on after a run of 64
        // bytes or more: the end of the long run it was handed.
        if blockwise {
          blockwise = false
          i = try self.coalescedEscapedBlocks(base: base, from: i, to: to, into: &sink)
        }
      #endif
      // The scan stores each block it reads behind `bufferCount`, so its load is the copy. Staged
      // bytes count for nothing until `bufferCount` moves over them, after the checks that can
      // throw. `bufferStringRun` takes what the buffer had no room for. PROGRESSION.md, "Staging
      // the escaped string tail: the scan's load is the copy".
      let at = Int(self.bufferCount)
      let scan = streamStringRunStaging(
        base: base, from: i, to: to, staging: UnsafeMutableRawPointer(self.bufferBase + at),
        room: Int(self.bufferCapacity) &- at
      )
      let run = scan.run
      let end = run.end

      if end > i {
        if self.highSurrogate != 0 {
          throw Self.loneHighSurrogateError(byteOffset: self.consumedByteCount &+ i)
        }
        let emitEnd = end == to ? try self.trimmingIncompleteUTF8(base: base, from: i, to: end) : end
        if emitEnd > i {
          try self.validateUTF8IfNeeded(
            base: base, from: i, to: emitEnd, containsNonASCII: run.containsNonASCII, reportAt: nil
          )
          let count = emitEnd &- i
          #if arch(arm64)
            blockwise = count >= 64
          #elseif arch(x86_64)
            blockwise = count >= 64 && self.blockKernelsAvailable
          #endif
          let staged = Swift.min(scan.staged, count)
          self.bufferCount &+= UInt32(staged)
          if staged < count {
            try self.bufferStringRun(
              base: base, from: i &+ staged, count: count &- staged, end: emitEnd, to: to,
              into: &sink
            )
          }
        }
        if emitEnd < end {
          try self.holdPendingUTF8(base: base, from: emitEnd, to: end)
        }
        i = end
      }

      guard i < to else {
        try self.flushStringBuffer(into: &sink, end: i)
        return i
      }

      let byte = base.load(fromByteOffset: i, as: UInt8.self)
      let byteAt = i
      i &+= 1
      if byte == .asciiQuote {
        if self.highSurrogate != 0 {
          throw Self.loneHighSurrogateError(byteOffset: self.consumedByteCount &+ byteAt)
        }
        try self.flushStringBuffer(into: &sink, end: byteAt)
        try self.record(.stringEnd, start: byteAt, length: 1, end: i, base: base, into: &sink)
        self.state = .afterValue
        return try self.fuseAfterValue(base: base, from: i, to: to, into: &sink)
      } else if byte == .asciiBackslash {
        if let next = try self.fusedEscapeEnd(
          base: base, from: i, to: to, coalescing: true, into: &sink
        ) {
          i = next
          continue
        }
        try self.flushStringBuffer(into: &sink, end: i)
        self.state = .escape
        return i
      } else {
        throw self.error(.unterminatedString, at: byteAt)
      }
    }
  }

  #if arch(arm64) || arch(x86_64)
    // The tail's content taken 64 bytes at a time by `stream_parsing_unescape_blocks` (Unescape.c),
    // which copies, decodes escapes and validates UTF-8 in one pass. On x86-64 the caller must have
    // checked `blockKernelsAvailable`. Reports no error of its own: a block the kernel will not
    // vouch for is read again by the per-run loop, which knows which byte to name.
    //
    // Out of line: inlined, it would put the kernel's bookkeeping in the per-run loop's registers.
    @inlinable
    @inline(never)
    mutating func coalescedEscapedBlocks<Sink: StreamParseSink & ~Copyable>(
      base: UnsafeRawPointer, from: Int, to: Int, into sink: inout Sink
    ) throws(JSONParsingError) -> Int {
      var i = from
      guard self.highSurrogate == 0, i >= Int(STREAM_PARSING_UNESCAPE_SOURCE_LEAD) else { return i }
      while to &- i >= Int(STREAM_PARSING_UNESCAPE_SOURCE_SLACK) {
        var at = Int(self.bufferCount)
        let capacity = Int(self.bufferCapacity)
        if capacity &- at < Int(STREAM_PARSING_UNESCAPE_TARGET_SLACK) {
          // Make room for a block, unless the buffer is a caller's small one that could never hold
          // one.
          guard capacity >= Int(STREAM_PARSING_UNESCAPE_TARGET_SLACK) else { break }
          try self.flushStringBuffer(into: &sink, end: i)
          at = 0
        }
        let source = base.advanced(by: i).assumingMemoryBound(to: UInt8.self)
        #if arch(x86_64)
          let result = stream_parsing_unescape_blocks_avx2(
            source, to &- i, self.bufferBase + at, capacity &- at
          )
        #else
          let result = stream_parsing_unescape_blocks(
            source, to &- i, self.bufferBase + at, capacity &- at
          )
        #endif
        self.bufferCount = UInt32(truncatingIfNeeded: at &+ (result.produced_and_reason &>> 2))
        i &+= result.consumed
        // Out of source or target slack: flush or leave, as the two tests above decide.
        guard result.produced_and_reason & 3 == Int(STREAM_PARSING_UNESCAPE_POSITIONAL) else {
          break
        }
      }
      return i
    }
  #endif

  // Finishes a string value whose scan stopped on an escape, instead of handing it back for a
  // rescan; what it cannot finish it leaves in `self.state`. It must not fuse the comma, because
  // the fields hold the run's *entry* stack, so it zeroes `self.depth` to make `fuseAfterValue`
  // decline. The direct spellings cost byte-fed LLM -5%. PROGRESSION.md, "Reading an escaped string
  // value inside the structural run".
  @inlinable
  @inline(never)
  mutating func consumeEscapedStringInRun<Sink: StreamParseSink & ~Copyable>(
    base: UnsafeRawPointer,
    quoteAt: Int,
    from: Int,
    to: Int,
    run: StreamStringRun,
    into sink: inout Sink
  ) throws(JSONParsingError) -> Int {
    // Entering from the structural run, nobody has set this yet, and a chunk ending mid-token would
    // otherwise resume structural.
    self.state = .inString
    // The run's write-back restores the real depth.
    self.depth = 0
    try self.record(.stringBegin, start: quoteAt, length: 1, end: from, base: base, into: &sink)
    return try self.stringRunBody(base: base, from: from, to: to, run: run, into: &sink)
  }

  // A key the structural run could not read in place, buffered and emitted whole at its closing
  // quote. Byte-fed input sends every key here.
  @inlinable
  @inline(never)
  mutating func consumeKeyRun<Sink: StreamParseSink & ~Copyable>(
    base: UnsafeRawPointer,
    from: Int,
    to: Int,
    into sink: inout Sink
  ) throws(JSONParsingError) -> Int {
    var i = from
    while true {
      let run = streamStringRun(base: base, from: i, to: to)
      let end = run.end

      if end > i {
        if self.highSurrogate != 0 {
          throw Self.loneHighSurrogateError(byteOffset: self.consumedByteCount &+ i)
        }
        self.keyContainsNonASCII = self.keyContainsNonASCII || run.containsNonASCII
        try self.appendToBuffer(base: base, from: i, count: end &- i, reportAt: i)
        i = end
      }

      guard i < to else { return i }

      let byte = base.load(fromByteOffset: i, as: UInt8.self)
      let byteAt = i
      i &+= 1
      if byte == .asciiQuote {
        if self.highSurrogate != 0 {
          throw Self.loneHighSurrogateError(byteOffset: self.consumedByteCount &+ byteAt)
        }
        try self.emitBufferedKey(into: &sink, reportAt: byteAt)
        self.state = .afterKey
        return i
      } else if byte == .asciiBackslash {
        if let fused = try self.fusedEscapeEnd(
          base: base, from: i, to: to, coalescing: false, into: &sink
        ) {
          i = fused
          continue
        }
        self.state = .escape
        return i
      } else {
        throw self.error(.unterminatedString, at: byteAt)
      }
    }
  }

  // An escape with a diagnostic, or one the chunk cuts, returns nil for the per-byte states, which
  // report it. `coalescing` must be a literal at every call site.
  @inlinable
  @inline(__always)
  mutating func fusedEscapeEnd<Sink: StreamParseSink & ~Copyable>(
    base: UnsafeRawPointer, from: Int, to: Int, coalescing: Bool, into sink: inout Sink
  ) throws(JSONParsingError) -> Int? {
    guard self.highSurrogate == 0, from < to else { return nil }
    let selector = base.load(fromByteOffset: from, as: UInt8.self)
    guard selector != .asciiLowerU else {
      if coalescing {
        return try self.coalescedUnicodeEscapeEnd(base: base, from: from, to: to, into: &sink)
      }
      return try self.fusedUnicodeEscapeEnd(base: base, from: from, to: to, into: &sink)
    }
    guard let decoded = streamDecodeSimpleEscape(selector) else { return nil }
    if coalescing {
      // A flush here delivers what was buffered *before* the escape, so it reports at the
      // backslash.
      try self.bufferStringScratch(UInt64(decoded), count: 1, into: &sink, reportAt: from &- 1)
    } else {
      try self.emitDecoded(byte: decoded, into: &sink, reportAt: from)
    }
    return from &+ 1
  }

  // Out of line: inline alongside the simple escapes, the hex decode cost `Fast Escaped string`
  // 18.5%. The coalescing arm is a second function because a literal passed to an `@inline(never)`
  // function is a runtime argument inside it.
  @inlinable
  @inline(never)
  mutating func fusedUnicodeEscapeEnd<Sink: StreamParseSink & ~Copyable>(
    base: UnsafeRawPointer, from: Int, to: Int, into sink: inout Sink
  ) throws(JSONParsingError) -> Int? {
    try self.unicodeEscapeEnd(base: base, from: from, to: to, into: &sink)
  }

  // Loops over a run of escapes, because text written as escapes is rarely one (the escaped corpus
  // averages eighteen in a row), and keeps the buffer's fill count in a register for the run.
  // Returns where the first escape it cannot take whole starts, so which escapes fall back to the
  // per-byte states, and where anything reports, is unchanged.
  @inlinable
  @inline(never)
  mutating func coalescedUnicodeEscapeEnd<Sink: StreamParseSink & ~Copyable>(
    base: UnsafeRawPointer, from: Int, to: Int, into sink: inout Sink
  ) throws(JSONParsingError) -> Int? {
    guard var escape = Self.unicodeEscape(base: base, from: from, to: to) else { return nil }
    var backslash = from &- 1
    var count = Int(self.bufferCount)
    var end: Int
    while true {
      let encoded = Self.utf8Word(escape.value)
      if count &+ encoded.count > Int(self.bufferCapacity) {
        self.bufferCount = UInt32(truncatingIfNeeded: count)
        try self.flushStringBuffer(into: &sink, end: backslash)
        count = 0
      }
      // In bounds: after the check `count` is at most `capacity - 1`, and `scratchByteCount` sits
      // behind the buffer.
      UnsafeMutableRawPointer(self.bufferBase + count).storeBytes(of: encoded.word, as: UInt64.self)
      count &+= encoded.count
      end = escape.end
      // A simple escape inside the run, such as a newline between two lines of escaped text, does
      // not end it.
      guard end &+ 2 <= to else { break }
      let pair = UInt16(littleEndian: base.loadUnaligned(fromByteOffset: end, as: UInt16.self))
      if pair == streamUnicodeEscapePrefix {
        guard let next = Self.unicodeEscape(base: base, from: end &+ 1, to: to) else { break }
        escape = next
      } else {
        guard UInt8(truncatingIfNeeded: pair) == .asciiBackslash,
          let decoded = streamDecodeSimpleEscape(UInt8(truncatingIfNeeded: pair &>> 8))
        else { break }
        escape = (UInt32(decoded), end &+ 2)
      }
      backslash = end
    }
    self.bufferCount = UInt32(truncatingIfNeeded: count)
    return end
  }

  @inlinable
  @inline(__always)
  mutating func unicodeEscapeEnd<Sink: StreamParseSink & ~Copyable>(
    base: UnsafeRawPointer, from: Int, to: Int, into sink: inout Sink
  ) throws(JSONParsingError) -> Int? {
    guard let escape = Self.unicodeEscape(base: base, from: from, to: to) else { return nil }
    // `emitScratch` reports at `reportAt &+ 1`, so `reportAt` must be the escape's *last* byte.
    try self.emitScalar(escape.value, into: &sink, reportAt: escape.end &- 1)
    return escape.end
  }

  // The escape whose `u` is at `from`; nil when it carries a diagnostic or the chunk cuts it.
  // Static, so asking does not copy the parser.
  @inlinable
  @inline(__always)
  static func unicodeEscape(
    base: UnsafeRawPointer, from: Int, to: Int
  ) -> (value: UInt32, end: Int)? {
    guard from &+ 5 <= to, let scalar = streamHexQuad(base: base, from: from &+ 1) else {
      return nil
    }
    let end = from &+ 5
    if scalar >= .highSurrogateFloor, scalar <= .highSurrogateCeiling {
      // The bounds test is first, so the load stays in the chunk.
      guard end &+ 6 <= to,
        UInt16(littleEndian: base.loadUnaligned(fromByteOffset: end, as: UInt16.self))
          == streamUnicodeEscapePrefix,
        let low = streamHexQuad(base: base, from: end &+ 2),
        low >= .lowSurrogateFloor, low <= .lowSurrogateCeiling
      else {
        return nil
      }
      let value =
        .utf8ThreeByteCeiling &+ ((scalar &- .highSurrogateFloor) << 10)
        &+ (low &- .lowSurrogateFloor)
      return (value, end &+ 6)
    } else if scalar >= .lowSurrogateFloor, scalar <= .lowSurrogateCeiling {
      return nil
    }
    return (scalar, end)
  }

  @inlinable
  mutating func consumeEscape<Sink: StreamParseSink & ~Copyable>(
    _ byte: UInt8,
    at offset: Int,
    into sink: inout Sink
  ) throws(JSONParsingError) {
    if byte == .asciiLowerU {
      self.unicodeValue = 0
      self.unicodeRemaining = 4
      self.state = .unicode
      return
    }
    // A high surrogate must be followed immediately by a low surrogate escape.
    if self.highSurrogate != 0 {
      throw Self.loneHighSurrogateError(byteOffset: self.consumedByteCount &+ (offset &- 1))
    }
    guard let decoded = streamDecodeSimpleEscape(byte) else {
      throw self.error(.invalidEscape, at: offset &- 1)
    }
    try self.emitDecoded(byte: decoded, into: &sink, reportAt: offset &- 1)
    self.state = self.stateAfterEscape
  }

  @inlinable
  mutating func consumeUnicodeDigit<Sink: StreamParseSink & ~Copyable>(
    _ byte: UInt8,
    at offset: Int,
    into sink: inout Sink
  ) throws(JSONParsingError) {
    guard let value = Self.hexValue(byte) else { throw self.error(.invalidEscape, at: offset &- 1) }
    self.unicodeValue = (self.unicodeValue &<< 4) | UInt16(truncatingIfNeeded: value)
    self.unicodeRemaining &-= 1
    guard self.unicodeRemaining == 0 else { return }

    let scalar = UInt32(self.unicodeValue)
    let pending = UInt32(self.highSurrogate)
    if scalar >= .highSurrogateFloor, scalar <= .highSurrogateCeiling {
      // A second high surrogate would silently replace the pending one, leaving the first lone.
      if pending != 0 {
        throw Self.loneHighSurrogateError(byteOffset: self.consumedByteCount &+ (offset &- 1))
      }
      self.highSurrogate = UInt16(truncatingIfNeeded: scalar)
      self.state = self.stateAfterEscape
      return
    }
    if scalar >= .lowSurrogateFloor, scalar <= .lowSurrogateCeiling, pending == 0 {
      throw self.error(.invalidEscape, at: offset &- 1)
    }
    if scalar >= .lowSurrogateFloor, scalar <= .lowSurrogateCeiling, pending != 0 {
      let combined =
        UInt32.utf8ThreeByteCeiling &+ ((pending &- .highSurrogateFloor) &<< 10)
        &+ (scalar &- .lowSurrogateFloor)
      self.highSurrogate = 0
      try self.emitScalar(combined, into: &sink, reportAt: offset &- 1)
    } else {
      if pending != 0 {
        throw Self.loneHighSurrogateError(byteOffset: self.consumedByteCount &+ (offset &- 1))
      }
      try self.emitScalar(scalar, into: &sink, reportAt: offset &- 1)
    }
    self.state = self.stateAfterEscape
  }

  // Out of line, and returning the error rather than throwing it, so the common path at each call
  // site is a compare against zero. Static, like `fail`: as a method every call site copied the
  // whole parser onto the stack, ahead of the byte-fed dispatch's hot branch targets, whose
  // placement then moved with its size.
  @inlinable
  @inline(never)
  static func loneHighSurrogateError(byteOffset: Int) -> JSONParsingError {
    JSONParsingError(reason: .invalidEscape, byteOffset: byteOffset)
  }

  @inlinable
  var stateAfterEscape: State {
    self.isKeyToken ? .inKey : .inString
  }

  // MARK: Numbers

  @inlinable
  mutating func resetNumber() {
    self.bufferCount = 0
  }

  // The scan is greedy over the number byte class and the token is parsed once, at its end, so a
  // number is reported exactly once, complete. PROGRESSION.md, "Numbers, whole: greedy scan,
  // structured parse".
  @inlinable
  mutating func consumeNumber<Sink: StreamParseSink & ~Copyable>(
    base: UnsafeRawPointer,
    from: Int,
    to: Int,
    into sink: inout Sink
  ) throws(JSONParsingError) -> Int {
    let end = streamNumberRunEnd(base: base, from: from, to: to)
    if end == to {
      // The token may continue in the next chunk; a document that ends inside a number is settled
      // by `finish`.
      try self.appendToBuffer(base: base, from: from, count: end &- from, reportAt: end)
      return end
    }
    if self.bufferCount == 0 {
      try self.emitNumber(base: base, from: from, to: end, into: &sink, reportAt: end)
    } else {
      try self.appendToBuffer(base: base, from: from, count: end &- from, reportAt: end)
      try self.emitBufferedNumber(into: &sink, reportAt: end)
    }
    self.state = .afterValue
    // Without this a number the chunk cut left the rest of its array to `fuseAfterValue`, which
    // goes back through the dispatcher for each number: Mesh in 16 KB chunks ran 15% behind bulk.
    // PROGRESSION.md, "Landed: a chunk-cut number hands the rest of its array back to
    // `fuseNumberRun`".
    if end &+ 1 < to, self.depth > 0,
      base.load(fromByteOffset: end, as: UInt8.self) == .asciiComma, !self.topIsObject
    {
      let resume = try self.fuseNumberRun(base: base, comma: end, to: to, into: &sink)
      // Already reset: `.number` buffers it from its first byte.
      guard resume >= 0 else {
        self.state = .number
        return ~resume
      }
      if resume != end { return resume }
    }
    return try self.fuseAfterValue(base: base, from: end, to: to, into: &sink)
  }

  @inlinable
  mutating func emitBufferedNumber<Sink: StreamParseSink & ~Copyable>(
    into sink: inout Sink, reportAt: Int
  ) throws(JSONParsingError) {
    let count = Int(self.bufferCount)
    try self.emitNumber(
      base: UnsafeRawPointer(self.bufferBase), from: 0, to: count, into: &sink,
      reportAt: reportAt
    )
    self.bufferCount = 0
  }

  // `to >= 8` is what keeps `streamShortInteger`'s backward load in bounds.
  @inlinable
  @inline(__always)
  mutating func emitNumber<Sink: StreamParseSink & ~Copyable>(
    base: UnsafeRawPointer,
    from: Int,
    to: Int,
    into sink: inout Sink,
    reportAt: Int
  ) throws(JSONParsingError) {
    // An unsigned integer of one to eight digits, which four of the seven corpus payloads are
    // mostly made of. The kernel's digit test doubles as the shape test, so this replaces the
    // checks below rather than adding to them.
    if to &- from <= 8, to >= 8,
      base.load(fromByteOffset: from, as: UInt8.self) != .asciiZero || to &- from == 1,
      let magnitude = streamShortInteger(base: base, from: from, end: to)
    {
      try self.recordNumber(
        start: from, length: to &- from, end: reportAt,
        base: base,
        info: NumberInfo(
          magnitude: magnitude,
          exponent: 0,
          digitCount: UInt16(truncatingIfNeeded: to &- from),
          flags: []
        ),
        into: &sink
      )
      return
    }
    try self.emitGeneralNumber(base: base, from: from, to: to, into: &sink, reportAt: reportAt)
  }

  // Out of line because `emitNumber` is inlined into the structural run, which is limited by its
  // size. The grammar is the segment order, so a byte it has no place for fails the final position
  // check rather than a tracked flag.
  @inlinable
  @inline(never)
  mutating func emitGeneralNumber<Sink: StreamParseSink & ~Copyable>(
    base: UnsafeRawPointer,
    from: Int,
    to: Int,
    into sink: inout Sink,
    reportAt: Int
  ) throws(JSONParsingError) {
    var flags = NumberInfo.Flags()
    var i = from
    if i < to, base.load(fromByteOffset: i, as: UInt8.self) == .asciiDash {
      flags.insert(.negative)
      i &+= 1
    }

    var magnitude: UInt64 = 0
    let integerStart = i
    i = streamAccumulateDigits(base: base, from: i, to: to, into: &magnitude, oneByteStep: true)
    let integerDigits = i &- integerStart
    do {
      guard integerDigits > 0 else { throw self.error(.invalidNumber, at: reportAt) }
      if integerDigits > 1, base.load(fromByteOffset: integerStart, as: UInt8.self) == .asciiZero {
        throw self.error(.invalidNumber, at: reportAt)
      }
    }

    var fractionDigits = 0
    if i < to, base.load(fromByteOffset: i, as: UInt8.self) == .asciiDot {
      flags.insert(.fraction)
      i &+= 1
      let fractionStart = i
      i = streamAccumulateDigits(base: base, from: i, to: to, into: &magnitude)
      fractionDigits = i &- fractionStart
      if fractionDigits == 0 { throw self.error(.invalidNumber, at: reportAt) }
    }

    var explicitExponent: Int32 = 0
    var exponentNegative = false
    if i < to, (base.load(fromByteOffset: i, as: UInt8.self) | 0x20) == .asciiLowerE {
      flags.insert(.exponent)
      i &+= 1
      if i < to {
        let sign = base.load(fromByteOffset: i, as: UInt8.self)
        if sign == .asciiDash {
          exponentNegative = true
          i &+= 1
        } else if sign == .asciiPlus {
          i &+= 1
        }
      }
      let exponentStart = i
      while i < to {
        let digit = base.load(fromByteOffset: i, as: UInt8.self) &- .asciiZero
        guard digit < 10 else { break }
        if explicitExponent < 10_000 {
          explicitExponent = explicitExponent &* 10 &+ Int32(digit)
        }
        i &+= 1
      }
      if i == exponentStart { throw self.error(.invalidNumber, at: reportAt) }
    }

    if i != to { throw self.error(.invalidNumber, at: reportAt) }

    let totalDigits = integerDigits &+ fractionDigits
    if totalDigits > 19 { flags.insert(.overflowed) }
    let signedExponent = exponentNegative ? -explicitExponent : explicitExponent
    let info = NumberInfo(
      magnitude: magnitude,
      exponent: Int16(clamping: Int(signedExponent) &- fractionDigits),
      digitCount: UInt16(clamping: totalDigits),
      flags: flags
    )
    try self.recordNumber(
      start: from, length: to &- from, end: reportAt, base: base, info: info, into: &sink
    )
  }

  // MARK: Literals

  @usableFromInline
  static let literalBytes: [[UInt8]] = [
    [.asciiLowerT, .asciiLowerR, .asciiLowerU, .asciiLowerE],
    [.asciiLowerF, .asciiLowerA, .asciiLowerL, .asciiLowerS, .asciiLowerE],
    [.asciiLowerN, .asciiLowerU, .asciiLowerL, .asciiLowerL],
  ]

  @inlinable
  mutating func startLiteral(kind: UInt8) {
    self.literalKind = kind
    self.literalIndex = 1
  }

  @inlinable
  mutating func consumeLiteral<Sink: StreamParseSink & ~Copyable>(
    base: UnsafeRawPointer,
    from: Int,
    to: Int,
    into sink: inout Sink
  ) throws(JSONParsingError) -> Int {
    let expected = Self.literalBytes[Int(self.literalKind)]
    var i = from
    while i < to && Int(self.literalIndex) < expected.count {
      let byte = base.load(fromByteOffset: i, as: UInt8.self)
      if byte != expected[Int(self.literalIndex)] {
        throw self.error(.invalidLiteral, at: i)
      }
      self.literalIndex &+= 1
      i &+= 1
    }
    if Int(self.literalIndex) == expected.count {
      // A literal cut by a chunk began in the previous one; its bytes are never read, so the
      // record names the part of it in this chunk.
      let start = Swift.max(i &- expected.count, 0)
      try self.record(
        self.literalKind == 2 ? .null : .boolean, start: start, length: i &- start, end: i,
        extra: self.literalKind == 0 ? 1 : 0, base: base, into: &sink
      )
      self.state = .afterValue
    }
    return i
  }

  // MARK: Buffer

  @inlinable
  mutating func appendToBuffer(
    base: UnsafeRawPointer, from: Int, count: Int, reportAt: Int
  ) throws(JSONParsingError) {
    guard count > 0 else { return }
    guard Int(self.bufferCount) &+ count <= Int(self.bufferCapacity) else {
      throw self.error(.bufferExhausted, at: reportAt)
    }
    UnsafeMutableRawPointer(self.bufferBase + Int(self.bufferCount))
      .copyMemory(from: base.advanced(by: from), byteCount: count)
    self.bufferCount &+= UInt32(count)
  }

  // MARK: Coalesced string content

  // A run at least as long as the buffer goes to the sink in place. At most sixteen bytes is one
  // unaligned load and store, not a libc `memmove` call; both slack checks bound it: sixteen
  // readable bytes before `to` in the source, sixteen writable before the end of the allocation
  // (buffer plus scratch) in the target.
  @inlinable
  mutating func bufferStringRun<Sink: StreamParseSink & ~Copyable>(
    base: UnsafeRawPointer, from: Int, count: Int, end: Int, to: Int, into sink: inout Sink
  ) throws(JSONParsingError) {
    if Int(self.bufferCount) &+ count > Int(self.bufferCapacity) {
      try self.flushStringBuffer(into: &sink, end: from)
      if count >= Int(self.bufferCapacity) {
        try self.record(
          .stringChunk, start: from, length: count, end: end, base: base, into: &sink
        )
        return
      }
    }
    let at = Int(self.bufferCount)
    if count <= 16, to &- from >= 16,
      at &+ 16 <= Int(self.bufferCapacity) &+ Self.scratchByteCount
    {
      UnsafeMutableRawPointer(self.bufferBase + at).storeBytes(
        of: base.loadUnaligned(fromByteOffset: from, as: SIMD16<UInt8>.self),
        as: SIMD16<UInt8>.self
      )
    } else {
      UnsafeMutableRawPointer(self.bufferBase + at)
        .copyMemory(from: base.advanced(by: from), byteCount: count)
    }
    self.bufferCount &+= UInt32(count)
  }

  // One to four bytes of `word` are meaningful. The rest of the 8-byte store lands past
  // `bufferCount` and never past the allocation: after the capacity check `bufferCount` is at most
  // `capacity - 1`, and the reserved `scratchByteCount` sits behind the buffer.
  @inlinable
  mutating func bufferStringScratch<Sink: StreamParseSink & ~Copyable>(
    _ word: UInt64, count: Int, into sink: inout Sink, reportAt: Int
  ) throws(JSONParsingError) {
    if Int(self.bufferCount) &+ count > Int(self.bufferCapacity) {
      try self.flushStringBuffer(into: &sink, end: reportAt)
    }
    UnsafeMutableRawPointer(self.bufferBase + Int(self.bufferCount))
      .storeBytes(of: word, as: UInt64.self)
    self.bufferCount &+= UInt32(count)
  }

  // Not `@inline(__always)`: that pulled the body into one of the tail's exits and cost
  // `Twitter full - bulk discarding` -1.8% p0.
  @inlinable
  mutating func flushStringBuffer<Sink: StreamParseSink & ~Copyable>(
    into sink: inout Sink, end: Int
  ) throws(JSONParsingError) {
    let count = Int(self.bufferCount)
    guard count > 0 else { return }
    self.bufferCount = 0
    try self.record(
      .stringChunk, start: 0, length: count, end: end,
      base: UnsafeRawPointer(self.bufferBase), into: &sink
    )
  }

  // The sink borrows the document's own bytes, so every reader must stay within the span's count.
  @inlinable
  @inline(__always)
  mutating func emitKeyInPlace<Sink: StreamParseSink & ~Copyable>(
    base: UnsafeRawPointer, from: Int, to: Int, containsNonASCII: Bool, into sink: inout Sink
  ) throws(JSONParsingError) {
    try self.validateUTF8IfNeeded(
      base: base, from: from, to: to, containsNonASCII: containsNonASCII, reportAt: to
    )
    try self.record(.key, start: from, length: to &- from, end: to &+ 1, base: base, into: &sink)
  }

  @inlinable
  mutating func emitBufferedKey<Sink: StreamParseSink & ~Copyable>(
    into sink: inout Sink, reportAt: Int
  ) throws(JSONParsingError) {
    let count = Int(self.bufferCount)
    let base = UnsafeRawPointer(self.bufferBase)
    try self.validateUTF8IfNeeded(
      base: base,
      from: 0,
      to: count,
      containsNonASCII: self.keyContainsNonASCII,
      reportAt: reportAt
    )
    try self.record(
      .key, start: 0, length: count, end: reportAt &+ 1, base: base, into: &sink
    )
    self.bufferCount = 0
    self.keyContainsNonASCII = false
  }

  // MARK: UTF-8

  // Forced inline: a one-byte chunk ends every string run at `to`, so byte-fed input asks this on
  // every content byte. Left to the optimizer it cost byte-fed LLM 1.4%.
  @inlinable
  @inline(__always)
  mutating func trimmingIncompleteUTF8(
    base: UnsafeRawPointer, from: Int, to: Int
  ) throws(JSONParsingError) -> Int {
    var index = to &- 1
    let lowest = Swift.max(from, to &- 4)
    while index >= lowest {
      let byte = base.load(fromByteOffset: index, as: UInt8.self)
      if byte < .utf8ContinuationFloor { return to }
      if byte >= .utf8TwoByteFloor {
        let needed = Self.sequenceLength(byte)
        let available = to &- index
        return available >= needed ? to : index
      }
      index &-= 1
    }
    return to
  }

  @inlinable
  mutating func holdPendingUTF8(
    base: UnsafeRawPointer, from: Int, to: Int
  ) throws(JSONParsingError) {
    let count = to &- from
    guard count <= 4 else { throw self.error(.invalidUTF8, at: from) }
    // An invalid lead can be rejected before anything is held, which leaves completion with only
    // the second byte constraints to check.
    let lead = base.load(fromByteOffset: from, as: UInt8.self)
    guard lead >= .utf8TwoByteMinimum, lead <= .utf8MaximumLead else {
      throw self.error(.invalidUTF8, at: from)
    }
    var held: UInt64 = 0
    for offset in 0..<count {
      held |= UInt64(base.load(fromByteOffset: from &+ offset, as: UInt8.self)) &<< (8 &* offset)
    }
    self.pendingUTF8 = held
    self.pendingUTF8Count = UInt8(count)
  }

  // Only continuation bytes are taken, and the sequence is validated like a contiguous one: filling
  // blindly swallowed the next byte, and emitting unvalidated accepted overlongs, encoded
  // surrogates and out-of-range leads.
  @inlinable
  mutating func completePendingUTF8<Sink: StreamParseSink & ~Copyable>(
    base: UnsafeRawPointer, count n: Int, into sink: inout Sink
  ) throws(JSONParsingError) -> Int {
    var held = self.pendingUTF8
    let leadAt = -Int(self.pendingUTF8Count)
    let lead = UInt8(truncatingIfNeeded: held)
    let needed = Self.sequenceLength(lead)
    var have = Int(self.pendingUTF8Count)
    var i = 0
    while have < needed && i < n {
      let byte = base.load(fromByteOffset: i, as: UInt8.self)
      guard byte >= .utf8ContinuationFloor, byte < .utf8TwoByteFloor else { break }
      held |= UInt64(byte) &<< (8 &* have)
      have &+= 1
      i &+= 1
    }
    self.pendingUTF8 = held
    if have < needed {
      if i == n {
        self.pendingUTF8Count = UInt8(have)
        return n
      }
      throw self.error(.invalidUTF8, at: leadAt)
    }
    self.pendingUTF8Count = 0
    // Only the second byte's constraints remain: the loop admitted only continuation bytes and the
    // hold rejected invalid leads. The contiguous validator would add its ASCII prescan, which
    // measured 32% of byte-fed non-ASCII throughput.
    if needed > 1 {
      let second = UInt8(truncatingIfNeeded: held &>> 8)
      switch lead {
      case .utf8ThreeByteFloor:
        guard second >= .utf8ThreeByteLowerBound else { throw self.error(.invalidUTF8, at: leadAt) }
      case .utf8SurrogateLead:
        guard second <= .utf8SurrogateCeiling else { throw self.error(.invalidUTF8, at: leadAt) }
      case .utf8FourByteFloor:
        guard second >= .utf8FourByteLowerBound else { throw self.error(.invalidUTF8, at: leadAt) }
      case .utf8MaximumLead:
        guard second <= .utf8MaximumSecond else { throw self.error(.invalidUTF8, at: leadAt) }
      default:
        break
      }
    }
    // A skip delivers nothing, and this is the one emission its string scanner shares with the
    // normal path.
    if self.state == .skippingString { return i }
    try self.recordInlineChunk(held, count: needed, end: i, into: &sink)
    return i
  }

  // How many of 0xC0, 0xE0 and 0xF0 the lead reaches, plus one: counted, so there is nothing to
  // predict. A continuation byte answers 1; `LookupTableTests` pins that. PROGRESSION.md,
  // "`sequenceLength`: counted, not branched, and not a nibble table".
  @inlinable
  package static func sequenceLength(_ lead: UInt8) -> Int {
    var length = 1
    if lead >= .utf8TwoByteFloor { length &+= 1 }
    if lead >= .utf8ThreeByteFloor { length &+= 1 }
    if lead >= .utf8FourByteFloor { length &+= 1 }
    return length
  }

  // The guard inlines everywhere and settles every ASCII run. Inlining the validator here too cost
  // byte-fed 2-5%.
  @inlinable
  @inline(__always)
  mutating func validateUTF8IfNeeded(
    base: UnsafeRawPointer,
    from: Int,
    to: Int,
    containsNonASCII: Bool,
    reportAt: Int?
  ) throws(JSONParsingError) {
    guard containsNonASCII else { return }
    try self.validateNonASCIIRun(base: base, from: from, to: to, reportAt: reportAt)
  }

  // The kernel is a leaf and the failure path one tail call, so a valid run saves the frame record
  // alone. With the walk and the throw inline it saved six registers per run; moving them out
  // gained raw LLM +5.2%.
  @inlinable
  @inline(never)
  mutating func validateNonASCIIRun(
    base: UnsafeRawPointer,
    from: Int,
    to: Int,
    reportAt: Int?
  ) throws(JSONParsingError) {
    if streamValidateUTF8Inline(base: base, from: from, to: to) { return }
    try Self.failInvalidUTF8(
      base: base, from: from, to: to, consumed: self.consumedByteCount, reportAt: reportAt
    )
  }

  // The throw is here too, so the only call left in `validateNonASCIIRun` is this one, in tail
  // position.
  @inlinable
  @inline(never)
  static func failInvalidUTF8(
    base: UnsafeRawPointer, from: Int, to: Int, consumed: Int, reportAt: Int?
  ) throws(JSONParsingError) {
    let at = Self.firstInvalidUTF8(base: base, from: from, to: to)
    if at < 0 { return }
    throw JSONParsingError(reason: .invalidUTF8, byteOffset: consumed &+ (reportAt ?? at))
  }

  // -1 if it finds none.
  @inlinable
  @inline(__always)
  static func firstInvalidUTF8(base: UnsafeRawPointer, from: Int, to: Int) -> Int {
    var i = from
    while i < to {
      let lead = base.load(fromByteOffset: i, as: UInt8.self)
      if lead < .utf8ContinuationFloor {
        i &+= 1
        continue
      }
      guard lead >= .utf8TwoByteMinimum, lead <= .utf8MaximumLead else { return i }
      let needed = Self.sequenceLength(lead)
      guard i &+ needed <= to else { return i }
      for offset in 1..<needed {
        let continuation = base.load(fromByteOffset: i &+ offset, as: UInt8.self)
        guard continuation >= .utf8ContinuationFloor, continuation < .utf8TwoByteFloor else {
          return i
        }
      }
      let second = base.load(fromByteOffset: i &+ 1, as: UInt8.self)
      switch lead {
      case .utf8ThreeByteFloor:
        guard second >= .utf8ThreeByteLowerBound else { return i }
      case .utf8SurrogateLead:
        guard second <= .utf8SurrogateCeiling else { return i }
      case .utf8FourByteFloor:
        guard second >= .utf8FourByteLowerBound else { return i }
      case .utf8MaximumLead:
        guard second <= .utf8MaximumSecond else { return i }
      default:
        break
      }
      i &+= needed
    }
    return -1
  }

  // MARK: Emission helpers

  // Reserved past `bufferCapacity` so a decoded escape has a stable address already in memory; four
  // bytes is the most any escape or rejoined sequence needs, and the store is a whole word. A local
  // via `withUnsafeBytes(of:)` cost LLM -14.2%. PROGRESSION.md, "The escape scratch: a reserved
  // region, not a stack local".
  @usableFromInline static let scratchByteCount = 8

  // A caller-supplied buffer donates its tail to the scratch above, hence this floor.
  @usableFromInline static let minimumBufferByteCount = 16

  @inlinable
  @inline(__always)
  var scratchBase: UnsafeMutablePointer<UInt8> {
    self.bufferBase + Int(self.bufferCapacity)
  }

  @inlinable
  mutating func emitScalar<Sink: StreamParseSink & ~Copyable>(
    _ value: UInt32, into sink: inout Sink, reportAt: Int
  ) throws(JSONParsingError) {
    let encoded = Self.utf8Word(value)
    try self.emitScratch(encoded.word, count: encoded.count, into: &sink, reportAt: reportAt)
  }

  // A scalar's UTF-8 encoding assembled little-endian in a register: the low `count` bytes.
  @inlinable
  @inline(__always)
  static func utf8Word(_ value: UInt32) -> (word: UInt64, count: Int) {
    let word: UInt64
    let count: Int
    if value < .utf8OneByteCeiling {
      word = UInt64(value)
      count = 1
    } else if value < .utf8TwoByteCeiling {
      word =
        UInt64(0xC0 | (value >> 6))
        | (UInt64(0x80 | (value & .utf8ContinuationMask)) &<< 8)
      count = 2
    } else if value < .utf8ThreeByteCeiling {
      word =
        UInt64(0xE0 | (value >> 12))
        | (UInt64(0x80 | ((value >> 6) & .utf8ContinuationMask)) &<< 8)
        | (UInt64(0x80 | (value & .utf8ContinuationMask)) &<< 16)
      count = 3
    } else {
      word =
        UInt64(0xF0 | (value >> 18))
        | (UInt64(0x80 | ((value >> 12) & .utf8ContinuationMask)) &<< 8)
        | (UInt64(0x80 | ((value >> 6) & .utf8ContinuationMask)) &<< 16)
        | (UInt64(0x80 | (value & .utf8ContinuationMask)) &<< 24)
      count = 4
    }
    return (word, count)
  }

  @inlinable
  mutating func emitDecoded<Sink: StreamParseSink & ~Copyable>(
    byte: UInt8, into sink: inout Sink, reportAt: Int
  ) throws(JSONParsingError) {
    try self.emitScratch(UInt64(byte), count: 1, into: &sink, reportAt: reportAt)
  }

  @inlinable
  @inline(__always)
  mutating func emitScratch<Sink: StreamParseSink & ~Copyable>(
    _ word: UInt64, count: Int, into sink: inout Sink, reportAt: Int
  ) throws(JSONParsingError) {
    if self.isKeyToken {
      try self.appendScratchToBuffer(word, count: count, reportAt: reportAt)
      return
    }
    try self.recordInlineChunk(word, count: count, end: reportAt &+ 1, into: &sink)
  }

  // Byte stores rather than a `copyMemory`, which would need the word in a stack slot.
  @inlinable
  mutating func appendScratchToBuffer(
    _ word: UInt64, count: Int, reportAt: Int
  ) throws(JSONParsingError) {
    guard Int(self.bufferCount) &+ count <= Int(self.bufferCapacity) else {
      throw self.error(.bufferExhausted, at: reportAt)
    }
    var remaining = word
    var at = Int(self.bufferCount)
    for _ in 0..<count {
      self.bufferBase[at] = UInt8(truncatingIfNeeded: remaining)
      remaining &>>= 8
      at &+= 1
    }
    self.bufferCount &+= UInt32(count)
  }

  // MARK: Container stack

  @inlinable
  @inline(__always)
  var topIsObject: Bool {
    Self.topIsObject(depth: self.depth, containers: self.containers)
  }

  // `@_transparent` for the reason `consumeStructuralRun` records. The caller must have checked
  // `depth < maximumDepth`.
  @_transparent
  @usableFromInline
  static func pushContainer(object: Bool, depth: inout Int, containers: inout UInt64) {
    let bit: UInt64 = 1 &<< Self.shiftAmount(depth)
    if object { containers |= bit } else { containers &= ~bit }
    depth &+= 1
  }

  // Truncating, not checked: the optimizer cannot prove `depth` is never negative, so
  // `UInt64(depth)` planted a trap at both container pushes, which also stops the surrounding
  // compares being if-converted. The guard above each use bounds `depth`.
  @inlinable
  @inline(__always)
  static func shiftAmount(_ depth: Int) -> UInt64 {
    UInt64(truncatingIfNeeded: depth)
  }

  // `depth` never exceeds `maximumDepth`, so the masking shift is exact and skips the overshift
  // guard a smart shift carries.
  @inlinable
  @inline(__always)
  static func topIsObject(depth: Int, containers: UInt64) -> Bool {
    depth > 0 && (containers &>> UInt64(depth &- 1)) & 1 == 1
  }

  // MARK: Diagnostics

  // Every error reports the absolute offset of the byte it was detected at, so where a document
  // fails does not depend on chunking. Errors found at a token's completion name its final byte.
  @inlinable
  func error(_ reason: JSONParsingError.Reason, at offset: Int) -> JSONParsingError {
    JSONParsingError(reason: reason, byteOffset: self.consumedByteCount &+ offset)
  }

  // Out of line: a typed `throw` expands to 25 instructions, with an OS version test for the weakly
  // linked `swift_willThrowTypedImpl` hook. Static, not a method: as a method every site copied all
  // of `self` onto the stack.
  @inlinable
  @inline(never)
  static func fail(_ reason: JSONParsingError.Reason, byteOffset: Int) throws(JSONParsingError) -> Never {
    throw JSONParsingError(reason: reason, byteOffset: byteOffset)
  }

  @inlinable
  @inline(never)
  static func fail(_ error: JSONParsingError) throws(JSONParsingError) -> Never {
    throw error
  }

  @inlinable
  static func hexValue(_ byte: UInt8) -> UInt32? {
    switch byte {
    case .asciiZero ... .asciiNine: UInt32(byte &- .asciiZero)
    case .asciiLowerA ... .asciiLowerF: UInt32(byte &- .asciiLowerA &+ 10)
    case .asciiUpperA ... .asciiUpperF: UInt32(byte &- .asciiUpperA &+ 10)
    default: nil
    }
  }
}
