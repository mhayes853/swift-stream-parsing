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
  // Structural states first, `done` last, so `isStructural` and each rung of `consumeStructural`
  // are one unsigned compare.
  @usableFromInline
  enum State: UInt8 {
    case value, firstValue, afterValue, key, firstKey, afterKey, done
    case inString, inKey, escape, unicode, number, literal
    // Past `done` so `isStructural` stays one compare.
    case skipping, skippingString, skippingEscape

    @inlinable
    var isStructural: Bool { self.rawValue <= State.done.rawValue }
  }

  @usableFromInline static let maximumDepth = 64

  // Exactly 64 bytes with no padding: growing the struct enlarges `parse`'s prologue copy and
  // shifts the sink in `PartialsStream`. Narrowed rather than bit-packed so stores don't become
  // read-modify-writes. PROGRESSION.md, "`JSONParser`'s field order is a cache-line decision".
  @usableFromInline var state = State.value
  // `bufferCount > 0` cannot stand in: a key starting with an escape has buffered nothing yet.
  @usableFromInline var isKeyToken = false
  @usableFromInline var keyContainsNonASCII = false
  // Opening quote consumed without recording `stringBegin` yet, so clean strings emit one `string`
  // event instead of begin/chunk/end.
  @usableFromInline var stringBeginPending = false
  @usableFromInline var literalKind: UInt8 = 0
  @usableFromInline var literalIndex: UInt8 = 0
  @usableFromInline var pendingUTF8Count: UInt8 = 0
  @usableFromInline var unicodeRemaining: UInt8 = 0
  @usableFromInline var skipEndDepth: UInt8 = 0
  // `fuseNumberRun`'s indent prediction across calls (without it indented arrays miss every inner
  // array, -7.2% raw). At offset 9 so earlier fields don't misalign the literal fused halfword store.
  @usableFromInline var numberRunIndent: UInt8 = 0

  @usableFromInline var unicodeValue: UInt16 = 0
  @usableFromInline var highSurrogate: UInt16 = 0

  // Placed in offsets 14–15 before `bufferCount` so padding isn't wasted (after `consumedByteCount`
  // they grew the struct to 66 bytes).
  @usableFromInline var ownsBuffer: Bool

  #if arch(x86_64)
    // Bit 0: block walk switch; bit 1: AVX2/PCLMULQDQ/BMI1/BMI2 support. Packed into the struct's
    // last free byte.
    @usableFromInline var blockPathBits: UInt8 = streamHasAVX2BlockKernels ? 0b11 : 0b01
  #else
    // Off forces the scalar ladder oracle for `StructuralBlockWalkTests`.
    @usableFromInline package var blockWalkEnabled = true
  #endif

  // Split from `UnsafeMutableBufferPointer` so capacity sits next to count (one 8-byte load).
  @usableFromInline var bufferCount: UInt32 = 0
  @usableFromInline var bufferCapacity: UInt32

  // 1 = object, 0 = array, indexed by depth. Adjacent to `depth` for one `ldp`/`stp` in the run loop.
  @usableFromInline var containers: UInt64 = 0
  @usableFromInline var depth = 0

  @usableFromInline var bufferBase: UnsafeMutablePointer<UInt8>

  // Chunk-straddling UTF-8 bytes packed little-endian.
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
    // Unsigned compare avoids `Int(UInt32.max)` overflow on 32-bit targets (wasm32, embedded).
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
    // Fast path for byte-fed ASCII string content; condition order is measured (`state` first).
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
      // Commit before `scalar` dies so borrowed spans stay valid.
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
      // Commit before rethrowing so prior tokens flush and any earlier deferred sink rejection wins.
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
    // Commit before the structural checks; `.number` moved to `.done` above so a repeated `finish()`
    // throws again instead of re-emitting.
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
      // Size test first so byte-fed and sub-block chunks skip loading `blockWalkEnabled`.
      if to &- from >= 64, self.blockWalkEnabled {
        return try self.structuralRun(base: base, from: from, to: to, blocks: true, into: &sink)
      }
    #elseif arch(x86_64)
      // Out of line: inlining both copies evicted `self` from `r14` (`Mesh - bulk` -7.8%).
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

  // Computed so the hot loop avoids a `static let` lazy addressor call.
  @inlinable
  @inline(__always)
  static var signalBitmap: UInt64 { streamWhitespaceBitmap | (1 &<< UInt64(UInt8.asciiQuote)) }

  // `byte` is <= space so its shift is exact; `next >= 64` aliases modulo 64, which is safe because
  // no valid non-quote structural token aliases whitespace/quote and the walk hands bad blocks back.
  @inlinable
  @inline(__always)
  static func signalsBlockWalk(_ byte: UInt8, _ next: UInt8) -> Bool {
    (streamWhitespaceBitmap &>> UInt64(byte)) & (signalBitmap &>> UInt64(next)) & 1 != 0
  }

  #if arch(arm64) || arch(x86_64)
    // State crosses via `self` rather than `inout` locals so the ladder doesn't make them
    // address-taken (Mesh -7.3%). Trailing whitespace is skipped so a returned block cannot re-signal.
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
      // Gate behind `<= space` so minified tokens skip the signal check.
      var byte = base.load(fromByteOffset: i, as: UInt8.self)
      if byte <= .asciiSpace {
        #if arch(arm64) || arch(x86_64)
          // Signal only on whitespace followed by whitespace or quote (not lone space before a
          // number: Mesh typed -10.6%), and stay inside this loop (a second exit cost 2-6%).
          // PROGRESSION.md, "When the walk runs: a signal in the ladder, a verdict per block".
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
      // A `true` return hands back a number's first byte for `.number` to re-read.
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
    // Raw-value ladder avoids a jump table and indirect branch per byte.
    let raw = state.rawValue
    // Shared ahead of the ladder so keys and string values inline one copy of `streamStringRun`.
    if byte == .asciiQuote, raw <= State.firstKey.rawValue, raw != State.afterValue.rawValue {
      let run = streamStringRun(base: base, from: cursor, to: to)
      let closed = run.end < to && base.load(fromByteOffset: run.end, as: UInt8.self) == .asciiQuote
      // Escaped keys and chunk-cut tokens rescan via the per-byte path; forwarding the prefix cost
      // `Pretty printed users` 3-7%.
      if raw <= State.firstValue.rawValue {
        self.isKeyToken = false
        guard closed else {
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
        // Folds away for constant-`.stream` sinks.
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
      case .asciiLowerT:
        // Whole-word literal match keeps the run going; chunk-cut literals fall back to `.literal`.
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
        let end = streamNumberRunEnd(base: base, from: at, to: to)
        guard end < to else {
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

  // Tight loop for subsequent numbers in an array; kept out of line so it doesn't spill the
  // structural run (byte-fed numbers -3%). Returns resume offset in `.afterValue`, or `~start` for
  // a chunk-cut number. PROGRESSION.md, "Landed: `fuseNumberRun`, an array's numbers taken without
  // the ladder".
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
        // Count spaces to verify `indent` rather than computing the next address from them (which
        // added 7 cycles/number to the critical path). `<`, not `<=`, keeps `start + 9` in bounds.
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

  // Skips a `consumeStructuralRun` trip after a value (including arrays; objects-only cost Canada
  // -3.8%). Callers must throw any rejection for the prior value first so error offsets stay exact.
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
      // Leave the quote for the structural run so the key is read in place, not buffered.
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
      // Out of line to keep `stringRunBody` small; chunk-ending backslashes stay here (-1.6%
      // byte-fed Twitter escaped if called).
      guard i < to else {
        self.state = .escape
        return i
      }
      return try self.coalescedEscapedStringTail(base: base, from: i, to: to, into: &sink)
    } else {
      throw self.error(.unterminatedString, at: byteAt)
    }
  }

  // Coalesces an escaped string tail into `bufferBase`; every non-throwing exit must flush. Out of
  // line (inlined cost raw LLM -52%), with literal `coalescing` (-4.9% if dynamic). PROGRESSION.md,
  // "Coalescing escaped string content".
  @inlinable
  @inline(never)
  mutating func coalescedEscapedStringTail<Sink: StreamParseSink & ~Copyable>(
    base: UnsafeRawPointer, from: Int, to: Int, into sink: inout Sink
  ) throws(JSONParsingError) -> Int {
    var i = from
    guard
      let fused = try self.fusedEscapeEnd(
        base: base, from: i, to: to, coalescing: true, into: &sink
      )
    else {
      self.state = .escape
      return i
    }
    i = fused
    // Spelled per arch: reading `blockKernelsAvailable` on arm64 perturbs cross-parser inlining.
    #if arch(arm64)
      var blockwise = true
    #elseif arch(x86_64)
      var blockwise = self.blockKernelsAvailable
    #endif
    while true {
      #if arch(arm64) || arch(x86_64)
        if blockwise {
          blockwise = false
          i = try self.coalescedEscapedBlocks(base: base, from: i, to: to, into: &sink)
        }
      #endif
      // Scan stages bytes behind `bufferCount` as it loads them; `bufferCount` advances only after
      // throwing checks pass. PROGRESSION.md, "Staging the escaped string tail: the scan's load is
      // the copy".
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
    // On x86-64 the caller must have checked `blockKernelsAvailable`. Kept out of line to avoid
    // spilling the per-run loop; blocks the C kernel declines fall back to the per-run loop for
    // exact diagnostics.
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
        guard result.produced_and_reason & 3 == Int(STREAM_PARSING_UNESCAPE_POSITIONAL) else {
          break
        }
      }
      return i
    }
  #endif

  // Avoids rescanning an escaped string found in the structural run. Zeroes `self.depth` so
  // `fuseAfterValue` declines (the fields hold the run's entry stack; direct spellings cost
  // byte-fed LLM -5%). PROGRESSION.md, "Reading an escaped string value inside the structural run".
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
    self.state = .inString
    // The structural run's `defer` restores the real depth.
    self.depth = 0
    try self.record(.stringBegin, start: quoteAt, length: 1, end: from, base: base, into: &sink)
    return try self.stringRunBody(base: base, from: from, to: to, run: run, into: &sink)
  }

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

  // Out of line: inlining hex decode with simple escapes cost `Fast Escaped string` 18.5%. Split
  // from `coalescedUnicodeEscapeEnd` so `coalescing` stays a compile-time constant.
  @inlinable
  @inline(never)
  mutating func fusedUnicodeEscapeEnd<Sink: StreamParseSink & ~Copyable>(
    base: UnsafeRawPointer, from: Int, to: Int, into sink: inout Sink
  ) throws(JSONParsingError) -> Int? {
    try self.unicodeEscapeEnd(base: base, from: from, to: to, into: &sink)
  }

  // Loops over consecutive escapes keeping `bufferCount` in a register; stops before any escape
  // needing per-byte diagnostics.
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
      // `scratchByteCount` past `bufferCapacity` keeps the 8-byte store in bounds.
      UnsafeMutableRawPointer(self.bufferBase + count).storeBytes(of: encoded.word, as: UInt64.self)
      count &+= encoded.count
      end = escape.end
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

  // Static so callers do not copy `self`.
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

  // Out-of-line static factory (not a throwing method) so call sites don't copy `self` onto the
  // stack or expand typed-throw glue on the hot path.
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

  // Greedy scan and single structured parse at completion. PROGRESSION.md, "Numbers, whole: greedy
  // scan, structured parse".
  @inlinable
  mutating func consumeNumber<Sink: StreamParseSink & ~Copyable>(
    base: UnsafeRawPointer,
    from: Int,
    to: Int,
    into sink: inout Sink
  ) throws(JSONParsingError) -> Int {
    let end = streamNumberRunEnd(base: base, from: from, to: to)
    if end == to {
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
    // Hand the rest of the array back to `fuseNumberRun` (without this, 16 KB Mesh ran 15% behind
    // bulk). PROGRESSION.md, "Landed: a chunk-cut number hands the rest of its array back to
    // `fuseNumberRun`".
    if end &+ 1 < to, self.depth > 0,
      base.load(fromByteOffset: end, as: UInt8.self) == .asciiComma, !self.topIsObject
    {
      let resume = try self.fuseNumberRun(base: base, comma: end, to: to, into: &sink)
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

  @inlinable
  @inline(__always)
  mutating func emitNumber<Sink: StreamParseSink & ~Copyable>(
    base: UnsafeRawPointer,
    from: Int,
    to: Int,
    into sink: inout Sink,
    reportAt: Int
  ) throws(JSONParsingError) {
    // `to >= 8` keeps `streamShortInteger`'s backward load in bounds; its digit check doubles as
    // the integer shape check.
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

  // Out of line so `emitNumber` stays small inside the structural run.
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

  // Up to 16 bytes uses an unaligned SIMD load/store instead of `memmove`, bounded by both slack
  // checks (`scratchByteCount` extends the target allocation).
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

  // 8-byte store stays in bounds via `scratchByteCount` past `bufferCapacity`.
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

  // Validated directly instead of via the contiguous validator, whose ASCII prescan cost 32% of
  // byte-fed non-ASCII throughput.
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

  // Branchless count (continuation bytes return 1, pinned by `LookupTableTests`). PROGRESSION.md,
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

  // Leaf kernel + tail call on error saves six callee-saved registers per run (raw LLM +5.2%).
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

  // Reserved past `bufferCapacity` for a stable 8-byte escape scratch; a stack local via
  // `withUnsafeBytes(of:)` cost LLM -14.2%. PROGRESSION.md, "The escape scratch: a reserved region,
  // not a stack local".
  @usableFromInline static let scratchByteCount = 8

  // Caller-supplied buffers donate their tail to `scratchByteCount`.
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

  // Truncating cast avoids a negative-depth trap that also blocks if-conversion; callers bound `depth`.
  @inlinable
  @inline(__always)
  static func shiftAmount(_ depth: Int) -> UInt64 {
    UInt64(truncatingIfNeeded: depth)
  }

  // `depth <= maximumDepth`, so the masking shift skips the overshift guard.
  @inlinable
  @inline(__always)
  static func topIsObject(depth: Int, containers: UInt64) -> Bool {
    depth > 0 && (containers &>> UInt64(depth &- 1)) & 1 == 1
  }

  // MARK: Diagnostics

  @inlinable
  func error(_ reason: JSONParsingError.Reason, at offset: Int) -> JSONParsingError {
    JSONParsingError(reason: reason, byteOffset: self.consumedByteCount &+ offset)
  }

  // Out-of-line static so call sites don't expand 25-instruction typed-throw glue or copy `self`.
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
