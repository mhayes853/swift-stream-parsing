// MARK: - JSONStreamFormat

/// Configuration for the JSON parser driven by a stream.
public struct JSONStreamFormat: Hashable, Sendable {
  /// Capacity of the parser's scratch buffer for keys, numbers, and escapes.
  public var bufferCapacity: Int

  public init(bufferCapacity: Int = 4096) {
    self.bufferCapacity = bufferCapacity
  }

  /// A JSON stream format with the given parser scratch-buffer capacity.
  public static func json(bufferCapacity: Int = 4096) -> Self {
    Self(bufferCapacity: bufferCapacity)
  }
}

// MARK: - PartialsStream

/// Incrementally parses bytes into `Value`'s ``StreamParseable/Partial`` state.
///
/// ```swift
/// var stream = PartialsStream<BlogPost>(from: .json())
/// try stream.next(chunk)
/// let post: BlogPost = try stream.finish()
/// ```
public struct PartialsStream<Value: StreamParseable>: ~Copyable {
  // Heap-allocated so sink frames' interior pointers survive moves.
  @usableFromInline let storage: UnsafeMutablePointer<Value.Partial>

  @usableFromInline
  static func allocateStorage() -> UnsafeMutablePointer<Value.Partial> {
    UnsafeMutablePointer<Value.Partial>.allocate(capacity: 1)
  }

  @usableFromInline var parser: JSONParser
  @usableFromInline var sink: PartialSink

  @usableFromInline var hasFinished = false
  @usableFromInline var hasParserFailed = false
  // Set by consuming finishes so `deinit` skips deinitializing the moved-out slot.
  @usableFromInline var hasTakenStorage = false

  /// An immutable snapshot of the current partial state.
  /// Copies the open element at each depth; use ``withView(_:)`` to read in place without copying.
  @inlinable
  public var current: Value.Partial { self.storage.pointee }

  /// Reads the current partial in place without copying the root value; use ``current`` to retain a whole snapshot.
  /// With `LifetimeView`, the view cannot outlive `body`; without it, callers must not let the
  /// view or pointer-backed projections escape `body` or cross parser mutations.
  ///
  /// ```swift
  /// try stream.next(byte)
  /// stream.withView { post in
  ///   render(post.title)
  /// }
  /// ```
#if !LifetimeView
  @unsafe
#endif
  public func withView<R>(_ body: (borrowing Value.Partial.View) throws -> R) rethrows -> R {
    try body(Value.Partial.streamView(UnsafeMutableRawPointer(self.storage)))
  }

  /// Creates a stream for `format`, optionally seeded with `initialValue`.
  ///
  /// ```swift
  /// var stream = PartialsStream<BlogPost>(from: .json())
  /// var inferred = PartialsStream(of: BlogPost.self, from: .json())
  /// ```
  // Must stay `@inlinable` so client-built schemas specialize `_openElement`/`_openValue` (~2.9%
  // of a parse). See PROGRESSION.md, "`PartialsStream`'s entry points must stay `@inlinable`".
  @inlinable
  public init(
    of type: Value.Type = Value.self,
    initialValue: Value.Partial = Value.Partial.streamInitialValue(),
    from format: JSONStreamFormat
  ) {
    let storage = Self.allocateStorage()
    storage.initialize(to: initialValue)
    self.storage = storage
    self.parser = JSONParser(bufferCapacity: format.bufferCapacity)
    // The parser validates every string byte, so destinations need not do it again.
    self.sink = PartialSink(
      root: UnsafeMutableRawPointer(storage), schema: Value.Partial.streamSchema,
      validatedUTF8: true
    )
  }

  deinit {
    // Consuming finishes leave the slot uninitialized to avoid refilling and destroying a copy.
    if !self.hasTakenStorage { self.storage.deinitialize(count: 1) }
    self.storage.deallocate()
  }

  /// Feeds a single byte into the parser; read ``current`` or ``withView(_:)`` to inspect state.
  /// Throws on malformed input or if the stream already finished or failed (recover with ``reset(to:)``).
  // Must stay `@inlinable` so `JSONParser.parse` specializes into callers (opaque cost half the
  // wall clock of byte-fed rows).
  @inlinable
  public mutating func next(_ byte: UInt8) throws {
    guard !self.hasParserFailed else { throw StreamParsingError.parserFailed }
    guard !self.hasFinished else { throw StreamParsingError.parserFinished }
    do {
      try self.parser.parse(byte: byte, into: &self.sink)
    } catch {
      self.hasParserFailed = true
      throw error
    }
  }

  /// Feeds a sequence of bytes into the parser; read ``current`` or ``withView(_:)`` to inspect state.
  /// Throws on malformed input or if the stream already finished or failed.
  @inlinable
  public mutating func next(_ bytes: some Sequence<UInt8>) throws {
    guard !self.hasParserFailed else { throw StreamParsingError.parserFailed }
    guard !self.hasFinished else { throw StreamParsingError.parserFinished }
    do {
      try self.parse(bytes)
    } catch {
      self.hasParserFailed = true
      throw error
    }
  }

  @usableFromInline
  mutating func parse(_ bytes: some Sequence<UInt8>) throws {
    let parsed: Void? = try bytes.withContiguousStorageIfAvailable { buffer in
      try self.parser.parse(buffer, into: &self.sink)
    }
    guard parsed == nil else { return }
    for byte in bytes {
      try self.parser.parse(byte: byte, into: &self.sink)
    }
  }

  /// Finishes parsing, consumes the stream, and converts the moved-out partial via ``StreamParseable/init(streamPartial:)``.
  /// Throws a parser error on invalid EOF or ``StreamParsingError/incompleteValue`` if required members are missing;
  /// use ``finishPartial()`` and ``StreamParseable/init(orInitial:)`` to accept partial documents.
  ///
  /// ```swift
  /// var stream = PartialsStream<BlogPost>(from: .json())
  /// try stream.next(bytes)
  /// let post = try stream.finish()
  /// ```
  @inlinable
  @discardableResult
  public consuming func finish() throws -> Value {
    guard !self.hasParserFailed else { throw StreamParsingError.parserFailed }
    guard !self.hasFinished else { throw StreamParsingError.parserFinished }
    do {
      try self.parser.finish(into: &self.sink)
    } catch {
      self.hasParserFailed = true
      throw error
    }
    // Bitwise move rather than `discard self`, because `parser` and `sink` own buffers needing `deinit`.
    let partial = self.storage.move()
    self.hasTakenStorage = true
    guard let value = Value(streamPartial: partial) else {
      throw StreamParsingError.incompleteValue
    }
    return value
  }

  /// Finishes parsing, consumes the stream, and moves out the final partial without copying.
  /// Throws on invalid EOF or if the stream already finished or failed.
  @inlinable
  public consuming func finishPartial() throws -> Value.Partial {
    guard !self.hasParserFailed else { throw StreamParsingError.parserFailed }
    guard !self.hasFinished else { throw StreamParsingError.parserFinished }
    do {
      try self.parser.finish(into: &self.sink)
    } catch {
      self.hasParserFailed = true
      throw error
    }
    let value = self.storage.move()
    self.hasTakenStorage = true
    return value
  }

  /// Finishes parsing, consumes the stream, and lends the final partial in place without copying.
  /// Follows the same borrowing and non-escaping rules as ``withView(_:)``.
#if !LifetimeView
  @unsafe
#endif
  public consuming func finishWithView<R>(
    _ body: (borrowing Value.Partial.View) throws -> R
  ) throws -> R {
    try self.finishInPlace()
    return try self.withView(body)
  }

  /// Finishes parsing, moves out the final partial without copying, and re-arms the stream for the next document.
  /// Reuses existing parser, sink, and storage allocations; throws on invalid EOF or prior failure.
  @inlinable
  public mutating func finishAndReset(
    to initialValue: Value.Partial = Value.Partial.streamInitialValue()
  ) throws -> Value.Partial {
    guard !self.hasParserFailed else { throw StreamParsingError.parserFailed }
    guard !self.hasFinished else { throw StreamParsingError.parserFinished }
    do {
      try self.parser.finish(into: &self.sink)
    } catch {
      self.hasParserFailed = true
      throw error
    }
    let value = self.storage.move()
    self.storage.initialize(to: initialValue)
    self.parser.reset()
    self.sink.reset()
    return value
  }

  // For the library's own iterators: they store their stream, so they cannot consume it.
  @inlinable
  mutating func finishInPlace() throws {
    guard !self.hasParserFailed else { throw StreamParsingError.parserFailed }
    guard !self.hasFinished else { throw StreamParsingError.parserFinished }
    self.hasFinished = true
    do {
      try self.parser.finish(into: &self.sink)
    } catch {
      self.hasParserFailed = true
      throw error
    }
  }

  // Out of line because EOF runs once; inlining `finish(into:)` bloated iterators' `next`
  // (AsyncProjected +7%). `@inline(never)` blocks CMO.
#if !LifetimeView
  @unsafe
#endif
  @usableFromInline
  @inline(never)
  mutating func finishInPlace<R>(
    withView body: (borrowing Value.Partial.View) throws -> R
  ) throws -> R {
    try self.finishInPlace()
    return try self.withView(body)
  }

  /// Discards the current parse state and re-arms the stream for a new document, reusing allocations.
  /// Valid in any state, including after a parser error or completion.
  @inlinable
  public mutating func reset(to initialValue: Value.Partial = Value.Partial.streamInitialValue()) {
    self.storage.pointee = initialValue
    self.parser.reset()
    self.sink.reset()
    self.hasFinished = false
    self.hasParserFailed = false
  }
}

extension PartialsStream where Value.Partial == Value {
  /// Creates a stream seeded with `initialValue`, inferring `Value` from a partial type.
  /// To seed a model type whose `Partial != Self`, spell `PartialsStream<Model>(initialValue:from:)`.
  ///
  /// ```swift
  /// var stream = PartialsStream(initialValue: BlogPost.Partial(), from: .json())
  /// ```
  @_disfavoredOverload
  @inlinable
  public init(initialValue: Value, from format: JSONStreamFormat) {
    self.init(of: Value.self, initialValue: initialValue, from: format)
  }
}
