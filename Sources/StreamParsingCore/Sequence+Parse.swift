// MARK: - One-shot parsing
// Synchronous forms stay `@inlinable` for the same reason as `PartialsStream.init`.

extension Sequence where Element == UInt8 {
  /// Parses a complete document from bytes into `Value`.
  ///
  /// ```swift
  /// let profile = try data.parse(Profile.self, from: .json())
  /// ```
  ///
  /// Throws a parser error if the input is not a complete document, or ``StreamParsingError/incompleteValue``
  /// if required members are missing. Parse `Value.Partial.self` to allow gaps:
  ///
  /// ```swift
  /// let partial = try data.parse(Profile.Partial.self, from: .json())
  /// let profile = Profile(orInitial: partial)
  /// ```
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
  /// Parses a complete document delivered in byte chunks into `Value`; chunks may split tokens or UTF-8 scalars.
  ///
  /// ```swift
  /// let profile = try chunks.parse(Profile.self, from: .json())
  /// ```
  ///
  /// Throws a parser error on invalid input or EOF, or ``StreamParsingError/incompleteValue`` if required members are missing.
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

// No AsyncSequence under Embedded Swift.
#if !hasFeature(Embedded)
  extension AsyncSequence where Element == UInt8 {
    /// Parses a complete document from an async byte sequence into `Value`, failing as soon as malformed input arrives.
    ///
    /// ```swift
    /// let profile = try await bytes.parse(Profile.self, from: .json())
    /// ```
    ///
    /// Defaults `isolation` to the caller's actor so non-`Sendable` sequences can be parsed.
    /// Throws upstream, parser, or ``StreamParsingError/incompleteValue`` errors.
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
    /// Parses a complete document from an async sequence of byte chunks into `Value`, failing as soon as malformed input arrives.
    ///
    /// ```swift
    /// let profile = try await chunks.parse(Profile.self, from: .json())
    /// ```
    ///
    /// Chunks may split tokens or UTF-8 scalars; `isolation` defaults to the caller's actor.
    /// Throws upstream, parser, or ``StreamParsingError/incompleteValue`` errors.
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
