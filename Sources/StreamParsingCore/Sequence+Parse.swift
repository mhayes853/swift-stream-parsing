// MARK: - One-shot parsing
//
// The drivers for a caller who wants the finished value and none of the states before it. Each is
// a `PartialsStream` fed the whole input and finished with the consuming `finish()`, so nothing is
// snapshotted along the way and the final partial is moved, not copied, into the conversion.
//
// The synchronous forms must stay `@inlinable` for the reason `PartialsStream.init` must: the
// schema has to be built in the client with `Value` concrete. The contiguous form then reaches the
// parser as one bulk `withContiguousStorageIfAvailable` call, the same path as a hand-written
// `next(bytes)` + `finish()`.

extension Sequence where Element == UInt8 {
  /// Parses a complete document into a value.
  ///
  /// ```swift
  /// let profile = try data.parse(Profile.self, from: .json())
  /// ```
  ///
  /// The conversion is strict: a document that leaves a member out throws
  /// ``StreamParsingError/incompleteValue``. A partial type is itself parseable and always
  /// converts, so parse into the partial to keep the gaps, and fill them with
  /// ``StreamParseable/init(orInitial:)``:
  ///
  /// ```swift
  /// let partial = try data.parse(Profile.Partial.self, from: .json())
  /// let profile = Profile(orInitial: partial)
  /// ```
  ///
  /// - Parameters:
  ///   - type: The type to parse. Inferred from the result when omitted.
  ///   - format: The format describing the parser that consumes the bytes.
  /// - Returns: The parsed value.
  /// - Throws: The parser's error when the bytes are not one complete document, and
  ///   ``StreamParsingError/incompleteValue`` when the document does not describe a whole value.
  @inlinable
  public func parse<Value: StreamParseable>(
    _ type: Value.Type = Value.self,
    from format: JSONStreamFormat
  ) throws -> Value {
    var stream = PartialsStream<Value>(from: format)
    try stream.next(self)
    return try stream.finish()
  }
}

extension Sequence where Element: Sequence<UInt8> {
  /// Parses a complete document, delivered in chunks, into a value.
  ///
  /// ```swift
  /// let profile = try chunks.parse(Profile.self, from: .json())
  /// ```
  ///
  /// A chunk may end anywhere, including inside a token or a multibyte scalar.
  ///
  /// - Parameters:
  ///   - type: The type to parse. Inferred from the result when omitted.
  ///   - format: The format describing the parser that consumes the chunks.
  /// - Returns: The parsed value.
  /// - Throws: The parser's error when the chunks are not one complete document, and
  ///   ``StreamParsingError/incompleteValue`` when the document does not describe a whole value.
  @inlinable
  public func parse<Value: StreamParseable>(
    _ type: Value.Type = Value.self,
    from format: JSONStreamFormat
  ) throws -> Value {
    var stream = PartialsStream<Value>(from: format)
    for chunk in self {
      try stream.next(chunk)
    }
    return try stream.finish()
  }
}

// Gated for the same reason as `AsyncSequence+Partials.swift`: no AsyncSequence under Embedded.
#if !hasFeature(Embedded)
  extension AsyncSequence where Element == UInt8 {
    /// Parses a complete document from an async sequence of bytes into a value.
    ///
    /// ```swift
    /// let profile = try await bytes.parse(Profile.self, from: .json())
    /// ```
    ///
    /// The bytes are parsed as they arrive, so malformed input throws without waiting for the
    /// sequence to end.
    ///
    /// - Parameters:
    ///   - type: The type to parse. Inferred from the result when omitted.
    ///   - format: The format describing the parser that consumes the bytes.
    ///   - isolation: The actor the sequence is iterated on. Defaults to the caller's, so a
    ///     sequence that is not `Sendable` can be parsed.
    /// - Returns: The parsed value.
    /// - Throws: The sequence's error, the parser's error when the bytes are not one complete
    ///   document, and ``StreamParsingError/incompleteValue`` when the document does not describe
    ///   a whole value.
    @inlinable
    public func parse<Value: StreamParseable>(
      _ type: Value.Type = Value.self,
      from format: JSONStreamFormat,
      isolation: isolated (any Actor)? = #isolation
    ) async throws -> Value {
      var stream = PartialsStream<Value>(from: format)
      for try await byte in self {
        try stream.next(byte)
      }
      return try stream.finish()
    }
  }

  extension AsyncSequence where Element: Sequence<UInt8> {
    /// Parses a complete document from an async sequence of byte chunks into a value.
    ///
    /// ```swift
    /// let profile = try await chunks.parse(Profile.self, from: .json())
    /// ```
    ///
    /// A chunk may end anywhere, including inside a token or a multibyte scalar. Each chunk is
    /// parsed as it arrives, so malformed input throws without waiting for the sequence to end.
    ///
    /// - Parameters:
    ///   - type: The type to parse. Inferred from the result when omitted.
    ///   - format: The format describing the parser that consumes the chunks.
    ///   - isolation: The actor the sequence is iterated on. Defaults to the caller's, so a
    ///     sequence that is not `Sendable` can be parsed.
    /// - Returns: The parsed value.
    /// - Throws: The sequence's error, the parser's error when the chunks are not one complete
    ///   document, and ``StreamParsingError/incompleteValue`` when the document does not describe
    ///   a whole value.
    @inlinable
    public func parse<Value: StreamParseable>(
      _ type: Value.Type = Value.self,
      from format: JSONStreamFormat,
      isolation: isolated (any Actor)? = #isolation
    ) async throws -> Value {
      var stream = PartialsStream<Value>(from: format)
      for try await chunk in self {
        try stream.next(chunk)
      }
      return try stream.finish()
    }
  }
#endif
