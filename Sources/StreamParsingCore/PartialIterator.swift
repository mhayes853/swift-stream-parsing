/// An observed partial value paired with whether EOF validation has succeeded.
/// The final completed update is emitted separately even when `value` has not changed.
public struct PartialUpdate<Value> {
  public var value: Value
  public var isComplete: Bool

  public init(value: Value, isComplete: Bool) {
    self.value = value
    self.isComplete = isComplete
  }
}

extension PartialUpdate: Equatable where Value: Equatable {}
extension PartialUpdate: Sendable where Value: Sendable {}

/// Single-pass, noncopyable iterator emitting an owned ``PartialUpdate`` per input element (including empty chunks) and one completed update at EOF.
/// Emits no initial update; after completion or any error, `next()` returns `nil` without reading further input.
public struct PartialIterator<
  Parseable: StreamParseable,
  Base: IteratorProtocol,
  Bytes: Sequence<UInt8>
>: ~Copyable {
  @usableFromInline
  var base: Base
  @usableFromInline
  var stream: PartialsStream<Parseable>
  @usableFromInline
  let bytes: (Base.Element) -> Bytes
  @usableFromInline
  var terminated = false

  init(
    base: Base,
    initialValue: Parseable.Partial,
    format: JSONStreamFormat,
    bytes: @escaping (Base.Element) -> Bytes
  ) {
    self.base = base
    self.stream = PartialsStream(initialValue: initialValue, from: format)
    self.bytes = bytes
  }

  public mutating func next() throws -> PartialUpdate<Parseable.Partial>? {
    guard !self.terminated else { return nil }
    do {
      if let element = self.base.next() {
        try self.stream.next(self.bytes(element))
        return PartialUpdate(value: self.stream.current, isComplete: false)
      }
      self.terminated = true
      try self.stream.finishInPlace()
      return PartialUpdate(value: self.stream.current, isComplete: true)
    } catch {
      self.terminated = true
      throw error
    }
  }
}

extension Sequence where Element == UInt8 {
  /// Returns a lazy ``PartialIterator`` that parses one byte per `next()` call.
  ///
  /// ```swift
  /// var updates = bytes.partialIterator(of: BlogPost.self, from: .json())
  /// while let update = try updates.next() {
  ///   print(update.value, update.isComplete)
  /// }
  /// ```
  public func partialIterator<Parseable: StreamParseable>(
    of type: Parseable.Type,
    from format: JSONStreamFormat
  ) -> PartialIterator<Parseable, Iterator, CollectionOfOne<UInt8>> {
    PartialIterator(
      base: self.makeIterator(),
      initialValue: Parseable.Partial.streamInitialValue(),
      format: format,
      bytes: { CollectionOfOne($0) }
    )
  }

  /// Returns a lazy ``PartialIterator`` seeded with `initialValue` that parses one byte per `next()` call.
  public func partialIterator<Value: StreamParseable>(
    initialValue: Value,
    from format: JSONStreamFormat
  ) -> PartialIterator<Value, Iterator, CollectionOfOne<UInt8>>
  where Value.Partial == Value {
    PartialIterator(
      base: self.makeIterator(),
      initialValue: initialValue,
      format: format,
      bytes: { CollectionOfOne($0) }
    )
  }

  /// Lends a borrowed view to `update` after each byte and to `completed` once at validated EOF (including final root-number digits).
  /// Under `LifetimeView`, views cannot escape; otherwise views are `@unsafe` and must not be retained across callbacks or parser mutations.
  /// Any parser or callback error stops iteration immediately and is rethrown.
  ///
  /// ```swift
  /// try bytes.withPartialViews(of: BlogPost.self, from: .json()) { view in
  ///   render(view)
  /// } completed: { view in
  ///   commit(view)
  /// }
  /// ```
#if !LifetimeView
  @unsafe
#endif
  public func withPartialViews<Parseable: StreamParseable>(
    of type: Parseable.Type,
    from format: JSONStreamFormat,
    update: (borrowing Parseable.Partial.View) throws -> Void,
    completed: (borrowing Parseable.Partial.View) throws -> Void = { _ in }
  ) throws {
    var stream = PartialsStream<Parseable>(from: format)
    for element in self {
      try stream.next(element)
      try stream.withView(update)
    }
    try stream.finishWithView(completed)
  }

  /// Seeded variant of ``withPartialViews(of:from:update:completed:)`` starting from `initialValue`.
#if !LifetimeView
  @unsafe
#endif
  public func withPartialViews<Value: StreamParseable>(
    initialValue: Value,
    from format: JSONStreamFormat,
    update: (borrowing Value.Partial.View) throws -> Void,
    completed: (borrowing Value.Partial.View) throws -> Void = { _ in }
  ) throws where Value.Partial == Value {
    var stream = PartialsStream(initialValue: initialValue, from: format)
    for element in self {
      try stream.next(element)
      try stream.withView(update)
    }
    try stream.finishWithView(completed)
  }
}

extension Sequence where Element: Sequence<UInt8> {
  /// Returns a lazy ``PartialIterator`` that parses one chunk per `next()` call.
  public func partialIterator<Parseable: StreamParseable>(
    of type: Parseable.Type,
    from format: JSONStreamFormat
  ) -> PartialIterator<Parseable, Iterator, Element> {
    PartialIterator(
      base: self.makeIterator(),
      initialValue: Parseable.Partial.streamInitialValue(),
      format: format,
      bytes: { $0 }
    )
  }

  /// Returns a lazy ``PartialIterator`` seeded with `initialValue` that parses one chunk per `next()` call.
  public func partialIterator<Value: StreamParseable>(
    initialValue: Value,
    from format: JSONStreamFormat
  ) -> PartialIterator<Value, Iterator, Element> where Value.Partial == Value {
    PartialIterator(
      base: self.makeIterator(),
      initialValue: initialValue,
      format: format,
      bytes: { $0 }
    )
  }

  /// Lends a borrowed view to `update` after each chunk and to `completed` once at validated EOF (including final root-number digits).
  /// Under `LifetimeView`, views cannot escape; otherwise views are `@unsafe` and must not be retained across callbacks or parser mutations.
  /// Any parser or callback error stops iteration immediately and is rethrown.
  ///
  /// ```swift
  /// try bytes.withPartialViews(of: BlogPost.self, from: .json()) { view in
  ///   render(view)
  /// } completed: { view in
  ///   commit(view)
  /// }
  /// ```
#if !LifetimeView
  @unsafe
#endif
  public func withPartialViews<Parseable: StreamParseable>(
    of type: Parseable.Type,
    from format: JSONStreamFormat,
    update: (borrowing Parseable.Partial.View) throws -> Void,
    completed: (borrowing Parseable.Partial.View) throws -> Void = { _ in }
  ) throws {
    var stream = PartialsStream<Parseable>(from: format)
    for element in self {
      try stream.next(element)
      try stream.withView(update)
    }
    try stream.finishWithView(completed)
  }

  /// Seeded variant of ``withPartialViews(of:from:update:completed:)`` starting from `initialValue`.
#if !LifetimeView
  @unsafe
#endif
  public func withPartialViews<Value: StreamParseable>(
    initialValue: Value,
    from format: JSONStreamFormat,
    update: (borrowing Value.Partial.View) throws -> Void,
    completed: (borrowing Value.Partial.View) throws -> Void = { _ in }
  ) throws where Value.Partial == Value {
    var stream = PartialsStream(initialValue: initialValue, from: format)
    for element in self {
      try stream.next(element)
      try stream.withView(update)
    }
    try stream.finishWithView(completed)
  }
}
