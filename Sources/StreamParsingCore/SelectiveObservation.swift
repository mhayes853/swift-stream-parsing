/// A throwing, single-pass iterator yielding owned `PartialUpdate` values.
public protocol PartialUpdateIteratorProtocol: ~Copyable {
  associatedtype Value
  mutating func next() throws -> PartialUpdate<Value>?
}

extension PartialIterator: PartialUpdateIteratorProtocol {}

extension PartialUpdateIteratorProtocol where Self: ~Copyable {
  /// Suppresses equal consecutive values while always preserving the final completed update.
  /// `equivalent` must compare any field-state distinctions the caller cares about.
  @inlinable
  public consuming func removeDuplicateUpdates(
    by equivalent: @escaping (Value, Value) -> Bool
  ) -> DistinctPartialIterator<Self> {
    DistinctPartialIterator(base: self, equivalent: equivalent)
  }

  @inlinable
  public consuming func removeDuplicateUpdates() -> DistinctPartialIterator<Self>
  where Value: Equatable {
    self.removeDuplicateUpdates(by: ==)
  }
}

/// Deduplicating iterator retaining only the last emitted update; errors terminate iteration.
public struct DistinctPartialIterator<Base: PartialUpdateIteratorProtocol & ~Copyable>:
  ~Copyable, PartialUpdateIteratorProtocol
{
  @usableFromInline
  var base: Base
  @usableFromInline
  let equivalent: (Base.Value, Base.Value) -> Bool
  @usableFromInline
  var previous: PartialUpdate<Base.Value>?
  @usableFromInline
  var terminated = false

  @inlinable
  init(base: consuming Base, equivalent: @escaping (Base.Value, Base.Value) -> Bool) {
    self.base = base
    self.equivalent = equivalent
  }

  @inlinable
  public mutating func next() throws -> PartialUpdate<Base.Value>? {
    guard !self.terminated else { return nil }
    do {
      while let update = try self.base.next() {
        if !update.isComplete, let previous = self.previous,
          self.equivalent(previous.value, update.value)
        {
          continue
        }
        self.previous = update
        return update
      }
      self.terminated = true
      return nil
    } catch {
      self.terminated = true
      throw error
    }
  }
}

extension PartialIterator {
  /// Projects an owned output from the borrowed view without snapshotting the whole root.
  /// Without `LifetimeView`, the view is `@unsafe` and must not escape `transform`; presence/null/completion are only as rich as the projected value.
  @inlinable
#if !LifetimeView
  @unsafe
#endif
  public consuming func project<Output>(
    _ transform: @escaping (borrowing Parseable.Partial.View) throws -> Output
  ) -> ProjectedPartialIterator<Parseable, Base, Bytes, Output> {
    ProjectedPartialIterator(base: self, transform: transform)
  }

  @inlinable
  mutating func nextProjected<Output>(
    _ transform: (borrowing Parseable.Partial.View) throws -> Output
  ) throws -> PartialUpdate<Output>? {
    guard !self.terminated else { return nil }
    do {
      if let element = self.base.next() {
        try self.stream.next(self.bytes(element))
        return PartialUpdate(value: try self.stream.withView(transform), isComplete: false)
      }
      self.terminated = true
      return PartialUpdate(
        value: try self.stream.finishInPlace(withView: transform), isComplete: true
      )
    } catch {
      self.terminated = true
      throw error
    }
  }
}

/// Lazy iterator owning its source and snapshotting only the projected output per update.
public struct ProjectedPartialIterator<
  Parseable: StreamParseable,
  Base: IteratorProtocol,
  Bytes: Sequence<UInt8>,
  Output
>: ~Copyable, PartialUpdateIteratorProtocol {
  @usableFromInline
  var base: PartialIterator<Parseable, Base, Bytes>
  @usableFromInline
  let transform: (borrowing Parseable.Partial.View) throws -> Output

  @inlinable
  init(
    base: consuming PartialIterator<Parseable, Base, Bytes>,
    transform: @escaping (borrowing Parseable.Partial.View) throws -> Output
  ) {
    self.base = base
    self.transform = transform
  }

  @inlinable
  public mutating func next() throws -> PartialUpdate<Output>? {
    try self.base.nextProjected(self.transform)
  }
}
