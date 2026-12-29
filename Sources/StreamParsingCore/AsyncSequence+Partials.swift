// Embedded Swift has no AsyncSequence in the 6.3 SDK.
#if !hasFeature(Embedded)
extension AsyncSequence where Element == UInt8 {
  /// Returns an ``AsyncPartialsSequence`` emitting a partial snapshot after each byte and at EOF.
  ///
  /// ```swift
  /// for try await partial in sequence.partials(of: MyModel.self, from: .json()) {
  ///   print(partial)
  /// }
  /// ```
  public func partials<Parseable: StreamParseable>(
    of type: Parseable.Type,
    from format: JSONStreamFormat
  ) -> AsyncPartialsSequence<Parseable, Self, CollectionOfOne<UInt8>> {
    AsyncPartialsSequence(
      base: self,
      format: format,
      initialValue: Parseable.Partial.streamInitialValue(),
      bytes: { CollectionOfOne($0) }
    )
  }

  /// Returns an ``AsyncPartialsSequence`` seeded with `initialValue`, emitting a snapshot after each byte and at EOF.
  public func partials<Value: StreamParseable>(
    initialValue: Value,
    from format: JSONStreamFormat
  ) -> AsyncPartialsSequence<Value, Self, CollectionOfOne<UInt8>> where Value.Partial == Value {
    AsyncPartialsSequence(
      base: self,
      format: format,
      initialValue: initialValue,
      bytes: { CollectionOfOne($0) }
    )
  }
}

extension AsyncSequence where Element: Sequence<UInt8> & Sendable {
  /// Returns an ``AsyncPartialsSequence`` emitting a partial snapshot after each chunk and at EOF.
  public func partials<Parseable: StreamParseable>(
    of type: Parseable.Type,
    from format: JSONStreamFormat
  ) -> AsyncPartialsSequence<Parseable, Self, Element> {
    AsyncPartialsSequence(
      base: self,
      format: format,
      initialValue: Parseable.Partial.streamInitialValue(),
      bytes: { $0 }
    )
  }

  /// Returns an ``AsyncPartialsSequence`` seeded with `initialValue`, emitting a snapshot after each chunk and at EOF.
  public func partials<Value: StreamParseable>(
    initialValue: Value,
    from format: JSONStreamFormat
  ) -> AsyncPartialsSequence<Value, Self, Element> where Value.Partial == Value {
    AsyncPartialsSequence(base: self, format: format, initialValue: initialValue, bytes: { $0 })
  }
}

final class AsyncPartialsSubscriber: Sendable {}

actor AsyncPartialsSubscription {
  private var subscriber: AsyncPartialsSubscriber?

  func claim(_ subscriber: AsyncPartialsSubscriber) -> Bool {
    if let currentSubscriber = self.subscriber {
      return currentSubscriber === subscriber
    } else {
      self.subscriber = subscriber
      return true
    }
  }
}

/// Single-subscriber `AsyncSequence` emitting a partial snapshot per input element and a final value at EOF.
/// A second iterator throws ``StreamParsingError/multipleSubscribers``; copies of the owning iterator share state.
/// Errors terminate iteration, after which subsequent `next()` calls return `nil`.
public struct AsyncPartialsSequence<
  Parseable: StreamParseable,
  Base: AsyncSequence,
  Seq: Sequence<UInt8>
>: AsyncSequence {
  public typealias Element = Parseable.Partial

  let base: Base
  let format: JSONStreamFormat
  let initialValue: Parseable.Partial
  let bytes: @Sendable (Base.Element) -> Seq
  let subscription = AsyncPartialsSubscription()

  // Iterators must be copyable; the box makes copies share the base iterator and the stream.
  final class Box<State> {
    let base: Base
    let subscriber = AsyncPartialsSubscriber()
    var baseIterator: Base.AsyncIterator?
    var stream: PartialsStream<Parseable>
    var hasClaimedSubscription: Bool?
    var hasTerminated = false
    var state: State

    init(base: Base, stream: consuming PartialsStream<Parseable>, state: State) {
      self.state = state
      self.base = base
      self.stream = stream
    }

    // `AsyncStream` returns `nil` on cancellation; re-check cancellation so a truncated stream
    // throws instead of finishing.
    func nextBaseElement() async throws -> Base.Element? {
      if self.baseIterator == nil {
        self.baseIterator = self.base.makeAsyncIterator()
      }
      guard let element = try await self.baseIterator?.next() else {
        try Task.checkCancellation()
        return nil
      }
      return element
    }
  }

  public struct AsyncIterator: AsyncIteratorProtocol {
    let box: Box<Void>
    let subscription: AsyncPartialsSubscription
    let bytes: @Sendable (Base.Element) -> Seq

    public mutating func next() async throws -> Element? {
      guard !self.box.hasTerminated else { return nil }
      do {
        if self.box.hasClaimedSubscription == nil {
          self.box.hasClaimedSubscription = await self.subscription.claim(self.box.subscriber)
        }
        guard self.box.hasClaimedSubscription == true else {
          throw StreamParsingError.multipleSubscribers
        }
        guard let nextValue = try await self.box.nextBaseElement() else {
          self.box.hasTerminated = true
          try self.box.stream.finishInPlace()
          return self.box.stream.current
        }
        try self.box.stream.next(self.bytes(nextValue))
        return self.box.stream.current
      } catch {
        // AsyncIteratorProtocol requires `nil` after throwing; stored in the box so copies
        // terminate together.
        self.box.hasTerminated = true
        throw error
      }
    }
  }

  public func makeAsyncIterator() -> AsyncIterator {
    AsyncIterator(
      box: Box(
        base: self.base,
        stream: PartialsStream(initialValue: self.initialValue, from: self.format),
        state: ()
      ),
      subscription: self.subscription,
      bytes: self.bytes
    )
  }
}

extension AsyncPartialsSequence: Sendable
where Parseable.Partial: Sendable, Base: Sendable, Seq: Sendable {}
#endif
