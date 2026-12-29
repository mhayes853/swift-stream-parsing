#if !hasFeature(Embedded)
  extension AsyncPartialsSequence {
    /// Observes a direct optional stored field on the partial root, tracking missing, null, incomplete, and complete states.
    ///
    /// ```swift
    /// @StreamParseable struct Response { var title: String? = nil }
    /// let titles = try chunks.partials(of: Response.self, from: .json())
    ///   .observeField(\.title)
    /// for try await update in titles {
    ///   print(update.value)      // ObservedField<StreamString>
    ///   print(update.isComplete) // True only after successful document finalization.
    /// }
    /// ```
    ///
    /// Shares the source's single subscription and emits one snapshot per input element plus a final EOF update.
    /// Throws `FieldObservationError.unsupportedField` for unregistered, computed, nested, or ambiguous paths.
    public func observeField<Field: StreamPartial>(
      _ path: KeyPath<Parseable.Partial, Field?>
    ) throws -> AsyncFieldObservationSequence<Parseable, Base, Seq, Field> {
      self.observeField(try ObservedFieldPath<Parseable, Field>(path))
    }

    /// Observes a direct nonoptional stored field on the partial root, starting as `missing` even if seeded with an initial value.
    ///
    /// ```swift
    /// @StreamParseable(partialMembers: .initialValue)
    /// struct Response { var count: Int = 0 }
    /// let counts = try chunks.partials(of: Response.self, from: .json()).observeField(\.count)
    /// for try await update in counts { print(update.value, update.isComplete) }
    /// ```
    ///
    /// Shares the source's single subscription and emits one snapshot per input element plus a final EOF update.
    /// Throws `FieldObservationError.unsupportedField` for unsupported paths.
    @_disfavoredOverload
    public func observeField<Field: StreamPartial>(
      _ path: KeyPath<Parseable.Partial, Field>
    ) throws -> AsyncFieldObservationSequence<Parseable, Base, Seq, Field> {
      self.observeField(try ObservedFieldPath<Parseable, Field>(path))
    }

    /// Observes a field using a pre-validated `ObservedFieldPath` without re-validating.
    ///
    /// ```swift
    /// let title = try ObservedFieldPath<Response, StreamString>(\.title)
    /// let updates = chunks.partials(of: Response.self, from: .json()).observeField(title)
    /// for try await update in updates { print(update.value, update.isComplete) }
    /// ```
    ///
    /// Shares the source's single subscription and emits one snapshot per input element plus a final EOF update.
    /// Iteration propagates upstream, parsing, subscription, and field-value errors, returning `nil` afterward.
    public func observeField<Path: StreamParseable, Field: StreamPartial>(
      _ path: ObservedFieldPath<Path, Field>
    ) -> AsyncFieldObservationSequence<Parseable, Base, Seq, Field>
    where Path.Partial == Parseable.Partial {
      AsyncFieldObservationSequence(source: self, path: ObservedFieldPath<Parseable, Field>(path))
    }
  }

  /// Async sequence of owned `ObservedField` snapshots paired with document completion.
  /// Iterator copies share cursor and tracking state; concurrent `next()` calls on copies are unsupported.
  public struct AsyncFieldObservationSequence<
    Parseable: StreamParseable,
    Base: AsyncSequence,
    Bytes: Sequence<UInt8>,
    Field: StreamPartial
  >: AsyncSequence {
    public typealias Element = PartialUpdate<ObservedField<Field>>
    let source: AsyncPartialsSequence<Parseable, Base, Bytes>
    let path: ObservedFieldPath<Parseable, Field>

    public struct AsyncIterator: AsyncIteratorProtocol {
      let box: AsyncPartialsSequence<Parseable, Base, Bytes>.Box<FieldObservationState>
      let subscription: AsyncPartialsSubscription
      let bytes: @Sendable (Base.Element) -> Bytes
      let path: ObservedFieldPath<Parseable, Field>

      public mutating func next() async throws -> Element? {
        let source = self.box
        guard !source.hasTerminated else { return nil }
        do {
          if source.hasClaimedSubscription == nil {
            source.hasClaimedSubscription = await self.subscription.claim(
              source.subscriber
            )
          }
          guard source.hasClaimedSubscription == true else {
            throw StreamParsingError.multipleSubscribers
          }
          let complete: Bool
          if let element = try await source.nextBaseElement() {
            try source.stream.nextObserving(
              self.bytes(element),
              state: &source.state
            )
            complete = false
          } else {
            source.hasTerminated = true
            try source.stream.finishObserving(state: &source.state)
            complete = true
          }
          return PartialUpdate(
            value: try self.path.snapshot(
              from: source.stream.storage,
              phase: source.state.phase
            ),
            isComplete: complete
          )
        } catch {
          source.hasTerminated = true
          throw error
        }
      }
    }

    public func makeAsyncIterator() -> AsyncIterator {
      AsyncIterator(
        box: AsyncPartialsSequence<Parseable, Base, Bytes>
          .Box(
            base: self.source.base,
            stream: PartialsStream(
              initialValue: self.source.initialValue,
              from: self.source.format
            ),
            state: FieldObservationState(offset: self.path.offset)
          ),
        subscription: self.source.subscription,
        bytes: self.source.bytes,
        path: self.path
      )
    }
  }

  extension AsyncFieldObservationSequence: Sendable
  where Parseable.Partial: Sendable, Base: Sendable, Bytes: Sendable {}
#endif
