#if !hasFeature(Embedded)
  extension PartialIterator {
    /// Observes a direct stored field's value and token state (`missing`/`null`/incomplete/complete); a seeded initial value still starts as `missing`.
    /// Must be called before consuming input; throws `FieldObservationError.unsupportedField` or `.alreadyStarted`.
    public consuming func observeField<Field: StreamPartial>(
      _ path: KeyPath<Parseable.Partial, Field?>
    ) throws -> FieldObservationIterator<Parseable, Base, Bytes, Field> {
      try self.observeField(ObservedFieldPath<Parseable, Field>(path))
    }

    @_disfavoredOverload
    public consuming func observeField<Field: StreamPartial>(
      _ path: KeyPath<Parseable.Partial, Field>
    ) throws -> FieldObservationIterator<Parseable, Base, Bytes, Field> {
      try self.observeField(ObservedFieldPath<Parseable, Field>(path))
    }

    /// Observes the field selected by a pre-validated path (rooted at the model or partial type).
    /// Throws `FieldObservationError.alreadyStarted` if the iterator has already started, finished, or failed.
    public consuming func observeField<Path: StreamParseable, Field: StreamPartial>(
      _ path: ObservedFieldPath<Path, Field>
    ) throws -> FieldObservationIterator<Parseable, Base, Bytes, Field>
    where Path.Partial == Parseable.Partial {
      guard self.stream.parser.consumedByteCount == 0,
        !self.terminated, !self.stream.hasFinished, !self.stream.hasParserFailed
      else {
        throw FieldObservationError.alreadyStarted
      }
      return FieldObservationIterator(base: self, path: ObservedFieldPath<Parseable, Field>(path))
    }
  }

  /// Emits an owned field state after each input element and once after validated EOF.
  /// Duplicate filtering compares field state as well as value. Errors terminate the iterator.
  public struct FieldObservationIterator<
    Parseable: StreamParseable,
    Base: IteratorProtocol,
    Bytes: Sequence<UInt8>,
    Field: StreamPartial
  >: ~Copyable, PartialUpdateIteratorProtocol {
    var base: PartialIterator<Parseable, Base, Bytes>
    let path: ObservedFieldPath<Parseable, Field>
    var observation: FieldObservationState

    init(
      base: consuming PartialIterator<Parseable, Base, Bytes>,
      path: ObservedFieldPath<Parseable, Field>
    ) {
      self.base = base
      self.path = path
      self.observation = FieldObservationState(offset: path.offset)
    }

    public mutating func next() throws -> PartialUpdate<ObservedField<Field>>? {
      guard !self.base.terminated else { return nil }
      do {
        let complete: Bool
        if let element = self.base.base.next() {
          try self.base.stream.nextObserving(self.base.bytes(element), state: &self.observation)
          complete = false
        } else {
          self.base.terminated = true
          try self.base.stream.finishObserving(state: &self.observation)
          complete = true
        }
        return PartialUpdate(
          value: try self.path.snapshot(
            from: self.base.stream.storage,
            phase: self.observation.phase
          ),
          isComplete: complete
        )
      } catch {
        self.base.terminated = true
        throw error
      }
    }
  }
#endif
