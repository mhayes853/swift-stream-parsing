#if !hasFeature(Embedded)
  extension AsyncPartialsSequence {
    /// Projects an owned output from the borrowed view per element and at EOF, without snapshotting the whole root.
    /// Shares the source's single-subscriber contract; without `LifetimeView`, the view is `@unsafe` and must not escape `transform`.
#if !LifetimeView
    @unsafe
#endif
    public func project<Output>(
      _ transform: @escaping @Sendable (borrowing Parseable.Partial.View) throws -> Output
    ) -> AsyncProjectedPartialsSequence<Parseable, Base, Seq, Output> {
      AsyncProjectedPartialsSequence(source: self, transform: transform)
    }
  }

  extension AsyncPartialsSequence {
    /// Wraps each emitted partial snapshot in a `PartialUpdate` carrying explicit document completion.
    public func updates() -> AsyncPartialUpdatesSequence<Parseable, Base, Seq> {
      AsyncPartialUpdatesSequence(source: self)
    }

    /// Emits `PartialUpdate` snapshots while suppressing equal consecutive values, always keeping the final EOF update.
    public func removeDuplicateUpdates(
      by equivalent: @escaping @Sendable (Element, Element) -> Bool
    ) -> AsyncDistinctPartialUpdates<AsyncPartialUpdatesSequence<Parseable, Base, Seq>, Element> {
      self.updates().removeDuplicateUpdates(by: equivalent)
    }

    public func removeDuplicateUpdates()
      -> AsyncDistinctPartialUpdates<AsyncPartialUpdatesSequence<Parseable, Base, Seq>, Element>
    where Element: Equatable {
      self.removeDuplicateUpdates { $0 == $1 }
    }
  }

  /// Owned partial snapshots paired with explicit document completion, sharing the source's subscription.
  public struct AsyncPartialUpdatesSequence<
    Parseable: StreamParseable,
    Base: AsyncSequence,
    Bytes: Sequence<UInt8>
  >: AsyncSequence {
    public typealias Element = PartialUpdate<Parseable.Partial>
    let source: AsyncPartialsSequence<Parseable, Base, Bytes>

    public struct AsyncIterator: AsyncIteratorProtocol {
      @usableFromInline
      var base: AsyncPartialsSequence<Parseable, Base, Bytes>.AsyncIterator
      public mutating func next() async throws -> Element? {
        guard let value = try await self.base.next() else { return nil }
        return PartialUpdate(value: value, isComplete: self.base.box.hasTerminated)
      }
    }

    public func makeAsyncIterator() -> AsyncIterator {
      AsyncIterator(base: self.source.makeAsyncIterator())
    }
  }

  extension AsyncPartialUpdatesSequence: Sendable
  where Parseable.Partial: Sendable, Base: Sendable, Bytes: Sendable {}

  extension AsyncPartialsSequence.AsyncIterator {
    @usableFromInline
    mutating func nextProjected<Output>(
      _ transform: @Sendable (borrowing Parseable.Partial.View) throws -> Output
    ) async throws -> PartialUpdate<Output>? {
      guard !self.box.hasTerminated else { return nil }
      do {
        if self.box.hasClaimedSubscription == nil {
          self.box.hasClaimedSubscription = await self.subscription.claim(self.box.subscriber)
        }
        guard self.box.hasClaimedSubscription == true else {
          throw StreamParsingError.multipleSubscribers
        }
        guard let element = try await self.box.nextBaseElement() else {
          self.box.hasTerminated = true
          return PartialUpdate(
            value: try self.box.stream.finishInPlace(withView: transform),
            isComplete: true
          )
        }
        try self.box.stream.next(self.bytes(element))
        return PartialUpdate(value: try self.box.stream.withView(transform), isComplete: false)
      } catch {
        self.box.hasTerminated = true
        throw error
      }
    }
  }

  /// Async sequence of projected `PartialUpdate` values sharing the source's single-subscriber and error semantics.
  public struct AsyncProjectedPartialsSequence<
    Parseable: StreamParseable,
    Base: AsyncSequence,
    Bytes: Sequence<UInt8>,
    Output
  >: AsyncSequence {
    public typealias Element = PartialUpdate<Output>
    let source: AsyncPartialsSequence<Parseable, Base, Bytes>
    @usableFromInline
    let transform: @Sendable (borrowing Parseable.Partial.View) throws -> Output

    public struct AsyncIterator: AsyncIteratorProtocol {
      @usableFromInline
      var base: AsyncPartialsSequence<Parseable, Base, Bytes>.AsyncIterator
      @usableFromInline
      let transform: @Sendable (borrowing Parseable.Partial.View) throws -> Output

      public mutating func next() async throws -> Element? {
        try await self.base.nextProjected(self.transform)
      }
    }

    public func makeAsyncIterator() -> AsyncIterator {
      AsyncIterator(base: self.source.makeAsyncIterator(), transform: self.transform)
    }
  }

  extension AsyncProjectedPartialsSequence: Sendable
  where Parseable.Partial: Sendable, Base: Sendable, Bytes: Sendable {}

  extension AsyncSequence {
    /// Suppresses equal consecutive update values while always emitting the final completed update.
    public func removeDuplicateUpdates<Value>(
      by equivalent: @escaping @Sendable (Value, Value) -> Bool
    ) -> AsyncDistinctPartialUpdates<Self, Value> where Element == PartialUpdate<Value> {
      AsyncDistinctPartialUpdates(base: self, equivalent: equivalent)
    }

    public func removeDuplicateUpdates<Value: Equatable & SendableMetatype>()
      -> AsyncDistinctPartialUpdates<
        Self, Value
      >
    where Element == PartialUpdate<Value> {
      self.removeDuplicateUpdates { $0 == $1 }
    }
  }

  /// Deduplicating `AsyncSequence` that retains only the last emitted update; iterator copies share state.
  public struct AsyncDistinctPartialUpdates<Base: AsyncSequence, Value>: AsyncSequence
  where Base.Element == PartialUpdate<Value> {
    public typealias Element = PartialUpdate<Value>
    let base: Base
    @usableFromInline
    let equivalent: @Sendable (Value, Value) -> Bool

    @usableFromInline
    final class Box {
      @usableFromInline
      var base: Base.AsyncIterator
      @usableFromInline
      var previous: Element?
      @usableFromInline
      var terminated = false
      @usableFromInline
      init(base: Base.AsyncIterator) { self.base = base }
    }

    public struct AsyncIterator: AsyncIteratorProtocol {
      @usableFromInline
      let box: Box
      @usableFromInline
      let equivalent: @Sendable (Value, Value) -> Bool

      @inlinable
      public mutating func next() async throws -> Element? {
        guard !self.box.terminated else { return nil }
        do {
          while let update = try await self.box.base.next() {
            if !update.isComplete, let previous = self.box.previous,
              self.equivalent(previous.value, update.value)
            {
              continue
            }
            self.box.previous = update
            return update
          }
          self.box.terminated = true
          return nil
        } catch {
          self.box.terminated = true
          throw error
        }
      }
    }

    public func makeAsyncIterator() -> AsyncIterator {
      AsyncIterator(box: Box(base: self.base.makeAsyncIterator()), equivalent: self.equivalent)
    }
  }

  extension AsyncDistinctPartialUpdates: Sendable where Base: Sendable {}
#endif
