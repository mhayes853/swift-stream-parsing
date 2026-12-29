extension Sequence where Element == UInt8 {
  /// Parses bytes incrementally, returning a snapshot after each byte and a final snapshot at EOF.
  ///
  /// ```swift
  /// let partials = try bytes.partials(of: MyModel.self, from: .json())
  /// print(partials.last)
  /// ```
  ///
  /// Throws if parsing or EOF validation fails.
  public func partials<Parseable: StreamParseable>(
    of type: Parseable.Type,
    from format: JSONStreamFormat
  ) throws -> [Parseable.Partial] {
    try self.collectPartials(from: PartialsStream<Parseable>(from: format))
  }

  /// Parses bytes incrementally from `initialValue`, returning a snapshot after each byte and at EOF.
  /// Throws if parsing or EOF validation fails.
  public func partials<Value: StreamParseable>(
    initialValue: Value,
    from format: JSONStreamFormat
  ) throws -> [Value] where Value.Partial == Value {
    try self.collectPartials(from: PartialsStream(initialValue: initialValue, from: format))
  }

  private func collectPartials<Value: StreamParseable>(
    from stream: consuming PartialsStream<Value>
  ) throws -> [Value.Partial] {
    var partials = [Value.Partial]()
    for byte in self {
      try stream.next(byte)
      partials.append(stream.current)
    }
    try partials.append(stream.finishPartial())
    return partials
  }
}

extension Sequence where Element: Sequence<UInt8> {
  /// Parses byte chunks incrementally, returning a snapshot after each chunk and a final snapshot at EOF.
  ///
  /// ```swift
  /// let partials = try batches.partials(of: MyModel.self, from: .json())
  /// ```
  ///
  /// Throws if parsing or EOF validation fails.
  public func partials<Parseable: StreamParseable>(
    of type: Parseable.Type,
    from format: JSONStreamFormat
  ) throws -> [Parseable.Partial] {
    try self.collectPartials(from: PartialsStream<Parseable>(from: format))
  }

  /// Parses byte chunks incrementally from `initialValue`, returning a snapshot after each chunk and at EOF.
  /// Throws if parsing or EOF validation fails.
  public func partials<Value: StreamParseable>(
    initialValue: Value,
    from format: JSONStreamFormat
  ) throws -> [Value] where Value.Partial == Value {
    try self.collectPartials(from: PartialsStream(initialValue: initialValue, from: format))
  }

  private func collectPartials<Value: StreamParseable>(
    from stream: consuming PartialsStream<Value>
  ) throws -> [Value.Partial] {
    var partials = [Value.Partial]()
    for bytes in self {
      try stream.next(bytes)
      partials.append(stream.current)
    }
    try partials.append(stream.finishPartial())
    return partials
  }
}
