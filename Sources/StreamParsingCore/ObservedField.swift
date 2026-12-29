/// A selected field's state in the input; `incomplete(nil)` means a token started without a
/// partial value yet, and `complete` means its closing delimiter arrived.
public enum ObservedField<Value> {
  case missing
  case null
  case incomplete(Value?)
  case complete(Value)
}

extension ObservedField: Equatable where Value: Equatable {}
extension ObservedField: Sendable where Value: Sendable {}

/// Failures configuring or reading a field observation.
public enum FieldObservationError: Error, Equatable, Sendable {
  /// The path is not a direct stored member in an object root's field table.
  case unsupportedField
  /// Observation must be installed before any input is parsed.
  case alreadyStarted
  /// A custom schema accepted a non-null token without populating the member.
  case unavailableValue
}

// Key paths are not supported by Embedded Swift.
#if !hasFeature(Embedded)
  /// Validated, reusable selection of a direct stored object field on `Parseable.Partial`.
  ///
  /// ```swift
  /// let title = try ObservedFieldPath<Response, StreamString>(\.title)
  /// ```
  ///
  /// Resolves aliases through the schema; throws `unsupportedField` for computed/nested/ignored
  /// paths or roots without a field table.
  public struct ObservedFieldPath<Parseable: StreamParseable, Field: StreamPartial>: Sendable {
    let offset: Int
    let optional: Bool

    public init(_ path: KeyPath<Parseable.Partial, Field?>) throws {
      self.offset = try Self.validate(path, optional: true)
      self.optional = true
    }

    @_disfavoredOverload
    public init(_ path: KeyPath<Parseable.Partial, Field>) throws {
      self.offset = try Self.validate(path, optional: false)
      self.optional = false
    }

    /// Re-roots a validated path at another spelling of the same `Partial` type.
    public init<Other: StreamParseable>(_ path: ObservedFieldPath<Other, Field>)
    where Other.Partial == Parseable.Partial {
      self.offset = path.offset
      self.optional = path.optional
    }

    private static func validate(
      _ path: PartialKeyPath<Parseable.Partial>,
      optional: Bool
    ) throws -> Int {
      // Offset alone is insufficient: a nested stored key path can share its containing field's.
      let schema = Parseable.Partial.streamSchema
      guard let offset = MemoryLayout<Parseable.Partial>.offset(of: path),
        schema.shape == .object, let entries = schema.fieldEntries
      else {
        throw FieldObservationError.unsupportedField
      }
      let fields = Parseable.Partial.streamObservationFields
      guard fields.contains(path),
        fields.lazy.filter({ MemoryLayout<Parseable.Partial>.offset(of: $0) == offset }).count == 1
      else {
        // Reject zero-sized overlapping members that share an offset.
        throw FieldObservationError.unsupportedField
      }
      for index in 0..<schema.fieldCount {
        if Int(entries[index].offset) == offset, entries[index].isOptional == optional {
          return offset
        }
      }
      throw FieldObservationError.unsupportedField
    }

    func snapshot(
      from root: UnsafeMutablePointer<Parseable.Partial>,
      phase: FieldObservationState.Phase
    ) throws -> ObservedField<Field> {
      switch phase {
      case .missing: return .missing
      case .null: return .null
      case .incompleteScalar: return .incomplete(nil)
      case .incompleteValue, .complete:
        // Validated slot read avoids copying the root and preserves nested `Optional` payloads.
        let address = UnsafeRawPointer(root).advanced(by: self.offset)
        let value: Field? =
          self.optional
          ? address.assumingMemoryBound(to: Field?.self).pointee
          : .some(address.assumingMemoryBound(to: Field.self).pointee)
        if phase == .incompleteValue { return .incomplete(value) }
        guard let value else { throw FieldObservationError.unavailableValue }
        return .complete(value)
      }
    }
  }
#endif

struct FieldObservationState {
  enum Phase { case missing, null, incompleteScalar, incompleteValue, complete }
  let offset: Int
  var phase = Phase.missing
  var depth = 0
  var pending = false
  var stringActive = false
  var containerDepth = 0

  mutating func beginContainer() {
    if self.depth == 1, self.pending {
      self.pending = false
      self.phase = .incompleteValue
      self.containerDepth = self.depth + 1
    }
    self.depth += 1
  }

  mutating func endContainer() {
    if self.depth == self.containerDepth {
      self.phase = .complete
      self.containerDepth = 0
    }
    self.depth -= 1
  }

  mutating func finishScalar(null: Bool = false) {
    if self.depth == 1, self.pending {
      self.phase = null ? .null : .complete
      self.pending = false
    }
  }

  mutating func settle(parserState: JSONParser.State) {
    // Numbers/literals have no start event; check parser state at chunk boundaries.
    if self.depth == 1, self.pending, parserState == .number || parserState == .literal {
      self.phase = .incompleteScalar
    }
  }
}

// `base` is borrowed for one parse or finish call and must not be retained. Skipped subtrees still
// deliver their closing event, so depth stays balanced without observing their interior.
struct FieldObservationSink: ~Copyable, StreamParseSink {
  let base: UnsafeMutablePointer<PartialSink>
  var observation: FieldObservationState

  var streamFailure: StreamSinkFailure? { self.base.pointee.streamFailure }

  mutating func beginObject() -> StreamContainerDisposition {
    self.observation.beginContainer()
    return self.base.pointee.beginObject()
  }
  mutating func beginArray() -> StreamContainerDisposition {
    self.observation.beginContainer()
    return self.base.pointee.beginArray()
  }
  mutating func endObject() {
    self.base.pointee.endObject()
    self.observation.endContainer()
  }
  mutating func endArray() {
    self.base.pointee.endArray()
    self.observation.endContainer()
  }
  mutating func key(_ bytes: Span<UInt8>) {
    self.base.pointee.key(bytes)
    guard self.observation.depth == 1 else { return }
    self.observation.pending = false
    guard let top = self.base.pointee.topFrame,
      top.pointee.pendingField >= 0,
      let entries = self.base.pointee.rootSchema.fieldEntries
    else { return }
    self.observation.pending =
      Int(entries[Int(top.pointee.pendingField)].offset) == self.observation.offset
  }
  mutating func stringBegin() {
    if self.observation.depth == 1, self.observation.pending {
      self.observation.pending = false
      self.observation.stringActive = true
      self.observation.phase = .incompleteValue
    }
    self.base.pointee.stringBegin()
  }
  mutating func stringChunk(_ bytes: Span<UInt8>) { self.base.pointee.stringChunk(bytes) }
  mutating func stringEnd() {
    self.base.pointee.stringEnd()
    if self.observation.stringActive {
      self.observation.stringActive = false
      self.observation.phase = .complete
    }
  }
  mutating func string(_ bytes: Span<UInt8>) {
    self.base.pointee.string(bytes)
    self.observation.finishScalar()
  }
  mutating func number(_ bytes: Span<UInt8>, info: NumberInfo) {
    self.base.pointee.number(bytes, info: info)
    self.observation.finishScalar()
  }
  mutating func boolean(_ value: Bool) {
    self.base.pointee.boolean(value)
    self.observation.finishScalar()
  }
  mutating func null() {
    self.base.pointee.null()
    self.observation.finishScalar(null: true)
  }
  mutating func commit() { self.base.pointee.commit() }
}

extension PartialsStream {
  mutating func nextObserving(_ bytes: some Sequence<UInt8>, state: inout FieldObservationState)
    throws
  {
    guard !self.hasParserFailed else { throw StreamParsingError.parserFailed }
    guard !self.hasFinished else { throw StreamParsingError.parserFinished }
    do {
      try withUnsafeMutablePointer(to: &self.sink) { base in
        var sink = FieldObservationSink(base: base, observation: state)
        defer { state = sink.observation }
        let parsed: Void? = try bytes.withContiguousStorageIfAvailable { buffer in
          try self.parser.parse(buffer, into: &sink)
        }
        if parsed == nil {
          for byte in bytes { try self.parser.parse(byte: byte, into: &sink) }
        }
        sink.observation.settle(parserState: self.parser.state)
      }
    } catch {
      self.hasParserFailed = true
      throw error
    }
  }

  mutating func finishObserving(state: inout FieldObservationState) throws {
    guard !self.hasParserFailed else { throw StreamParsingError.parserFailed }
    guard !self.hasFinished else { throw StreamParsingError.parserFinished }
    self.hasFinished = true
    do {
      try withUnsafeMutablePointer(to: &self.sink) { base in
        var sink = FieldObservationSink(base: base, observation: state)
        defer { state = sink.observation }
        try self.parser.finish(into: &sink)
      }
    } catch {
      self.hasParserFailed = true
      throw error
    }
  }
}
