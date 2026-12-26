// Completion records are used only by converted containers. Source frames retain their usual
// layout and routes; the source schema is owned by these hooks and by the wrapper schema.
@usableFromInline
struct _StreamCompletedValueHooks: Sendable {
  @usableFromInline let source: StreamSchema
  @usableFromInline let begin: @Sendable (UnsafeMutableRawPointer) -> UnsafeMutableRawPointer
  @usableFromInline let finish: @Sendable (UnsafeMutableRawPointer) -> StreamApplyResult

  // Inlinable for `ConvertedPartial.streamSchema`, which builds these in the client.
  @inlinable
  init(
    source: StreamSchema,
    begin: @escaping @Sendable (UnsafeMutableRawPointer) -> UnsafeMutableRawPointer,
    finish: @escaping @Sendable (UnsafeMutableRawPointer) -> StreamApplyResult
  ) {
    self.source = source
    self.begin = begin
    self.finish = finish
  }
}

@usableFromInline
struct _StreamPendingCompletedValue {
  @usableFromInline let depth: Int
  @usableFromInline let storage: UnsafeMutableRawPointer
  @usableFromInline let hooks: _StreamCompletedValueHooks

  @usableFromInline
  init(depth: Int, storage: UnsafeMutableRawPointer, hooks: _StreamCompletedValueHooks) {
    self.depth = depth
    self.storage = storage
    self.hooks = hooks
  }
}

/// Converts a completed source representation to a model value, and a model value back to
/// its source representation. Unlike `StreamStringConvertible`, conversion is not incremental.
///
/// Use `@StreamParseableMember(completedConversion: Strategy.self)` on a model member.
/// `convertToValue` runs once per completed occurrence; later snapshots and document EOF
/// reuse the cached result. `convertFromValue` is used by the model's `streamPartialValue`.
public protocol StreamCompletedValueConversion: SendableMetatype {
  associatedtype Source: StreamPartial & Sendable
  associatedtype Value: Sendable

  /// The concrete conversion failure type, inferred as `Never` for nonthrowing strategies.
  associatedtype ConversionError: Error

  /// Validates and converts a completed, non-null source value.
  /// - Parameter source: A view of the parsed source. With `LifetimeView` it cannot escape this
  ///   call; otherwise it is an unsafe pointer projection that must not be retained.
  /// - Returns: The value cached in the partial and used when constructing the model.
  /// - Throws: A strategy-defined error if the completed source is invalid. Parsing reports
  ///   `StreamSinkFailure.Reason.conversionFailed`; the partial retains `conversionError`.
#if !LifetimeView
  @unsafe
#endif
  static func convertToValue(_ source: borrowing Source.View) throws(ConversionError) -> Value

  /// Reconstructs a source representation without invoking `convertToValue`.
  /// - Parameter value: A model value being converted into its partial representation.
  /// - Returns: A valid, completed source that converts back to a semantically equivalent value.
  ///   Its spelling need not match the original input. This operation must not fail.
  static func convertFromValue(_ value: Value) -> Source
}

extension StreamCompletedValueConversion {
  /// Converts a source as though the parser had just completed it.
  ///
  /// `Source` is a partial type, so nothing in `source` records whether it finished. Calling this
  /// asserts that it did: that the value's closing token was seen. It does not assert that every
  /// member is present; a completed object source can still be missing members, exactly as one
  /// the parser completes on `{"a": 1}`.
  ///
  /// The result is the value `ConvertedPartial` would cache for the same source. Use it to decode
  /// a model member when no partial is needed.
  ///
  /// - Parameter source: A source, such as one rebuilt from a stored snapshot. A snapshot of an
  ///   unfinished source converts (or fails) as if it had finished.
  /// - Throws: The strategy's conversion error.
  @inlinable
  public static func value(
    fromCompletedSource source: consuming Source
  ) throws(ConversionError) -> Value {
    var source = source
    return try withUnsafeMutablePointer(to: &source) { pointer throws(ConversionError) in
      try convertToValue(Source.streamView(UnsafeMutableRawPointer(pointer)))
    }
  }
}

/// Incremental source storage and a cached completed conversion.
///
/// A converted partial is its own partial, so it can be streamed directly:
/// `PartialsStream<ConvertedPartial<Strategy>>`.
///
/// ```swift
/// // For a member annotated with completedConversion:
/// let received = partial.createdAt?.source
/// let converted = partial.createdAt?.value // nil until its source value completes
/// ```
/// Missing/null remain outside this wrapper. A repeated key resets both source and result.
public struct ConvertedPartial<Strategy: StreamCompletedValueConversion>:
  StreamPartial, StreamContainerPartial, Sendable
{
  // Stored under underscored names so the inlinable schema below can write them; a
  // `public private(set)` property's setter is out of an inlinable body's reach.
  @usableFromInline var _source: Strategy.Source
  @usableFromInline var _value: Strategy.Value?
  @usableFromInline var _conversionError: Strategy.ConversionError?

  /// The source as received so far.
  @inlinable public var source: Strategy.Source { self._source }

  /// The converted value, cached once the source completed; `nil` before and after a failure.
  @inlinable public var value: Strategy.Value? { self._value }

  /// The original conversion error, or `nil` before conversion and after success.
  @inlinable public var conversionError: Strategy.ConversionError? { self._conversionError }

  public init() {
    self._source = Strategy.Source.streamInitialValue()
  }

  /// Builds a completed partial from a model value, calling only `convertFromValue`.
  public init(value: Strategy.Value) {
    self._source = Strategy.convertFromValue(value)
    self._value = value
  }

  /// A partial in the state parsing leaves once `source` is completed.
  ///
  /// As with ``StreamCompletedValueConversion/value(fromCompletedSource:)``, this asserts that the
  /// source's closing token was seen, not that every member is present. The conversion runs once:
  /// on success `value` is cached; on failure `conversionError` is set and `source` is kept.
  ///
  /// Unlike ``init(value:)``, the source is kept as given, not rebuilt by `convertFromValue`.
  public init(completedSource source: consuming Strategy.Source) {
    self._source = source
    _ = self.complete()
  }

  public static func streamInitialValue() -> Self { Self() }

#if LifetimeView
  public struct View: ~Copyable, ~Escapable {
    private let storage: UnsafeMutablePointer<ConvertedPartial>

    @_lifetime(borrow storage)
    fileprivate init(_ storage: UnsafeMutableRawPointer) {
      self.storage = storage.assumingMemoryBound(to: ConvertedPartial.self)
    }

    public var source: Strategy.Source.View {
      @_lifetime(borrow self)
      get {
        _overrideLifetime(
          Strategy.Source.streamView(sourceAddress(self.storage)),
          borrowing: self
        )
      }
    }

    public var value: Strategy.Value? { self.storage.pointee.value }
    public var conversionError: Strategy.ConversionError? { self.storage.pointee.conversionError }
  }

  @_lifetime(borrow storage)
  public static func streamView(_ storage: UnsafeMutableRawPointer) -> View { View(storage) }
#else
  @unsafe
  public struct View: ~Copyable {
    private let storage: UnsafeMutablePointer<ConvertedPartial>

    fileprivate init(_ storage: UnsafeMutableRawPointer) {
      self.storage = storage.assumingMemoryBound(to: ConvertedPartial.self)
    }

    public var source: Strategy.Source.View {
      Strategy.Source.streamView(sourceAddress(self.storage))
    }

    public var value: Strategy.Value? { self.storage.pointee.value }
    public var conversionError: Strategy.ConversionError? { self.storage.pointee.conversionError }
  }

  @unsafe
  public static func streamView(_ storage: UnsafeMutableRawPointer) -> View { View(storage) }
#endif

  // Everything the schema's closures call is inlinable, as `StreamArray.streamSchema` is, so the
  // closures are built in the client with `Strategy` concrete. Built in this module they ran as
  // unspecialised generic code: `complete()` and a collection strategy's collecting loop fetched
  // generic metadata per element, half the time of a `[Date]` (see PROGRESSION.md).

  @inlinable
  static func sourceAddress(_ storage: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer {
    sourceAddress(storage.assumingMemoryBound(to: Self.self))
  }

  @inlinable
  static func sourceAddress(_ storage: UnsafeMutablePointer<Self>) -> UnsafeMutableRawPointer {
    withUnsafeMutablePointer(to: &storage.pointee._source) { UnsafeMutableRawPointer($0) }
  }

  @inlinable
  mutating func resetSource() {
    self._source = Strategy.Source.streamInitialValue()
    self._value = nil
    self._conversionError = nil
  }

  @inlinable
  mutating func complete() -> StreamApplyResult {
    do {
      self._value = try withUnsafeMutablePointer(to: &self._source) {
        pointer throws(Strategy.ConversionError) in
        try Strategy.convertToValue(Strategy.Source.streamView(UnsafeMutableRawPointer(pointer)))
      }
      return .applied
    } catch {
      self._conversionError = error
      return .conversionFailed
    }
  }

  @inlinable
  public static var streamSchema: StreamSchema {
    StreamSchemaCache.shared.schema(for: Self.self) {
      let source = Strategy.Source.streamSchema
      return StreamSchema(
        shape: source.shape,
        // A string resets the source at its opening call and converts at its closing one, which
        // for a whole string are the same call.
        applyString: { storage, _, bytes, info in
          guard source.shape == .scalar else { return .unsupported }
          let p = storage.assumingMemoryBound(to: Self.self)
          if info.flags.contains(.begin) { p.pointee.resetSource() }
          let result = source.applyString(
            Self.sourceAddress(storage),
            StreamSchema.wholeValueField,
            bytes,
            info
          )
          return result == .applied && info.flags.contains(.end) ? p.pointee.complete() : result
        },
        applyNumber: { storage, _, bytes, info in
          guard source.shape == .scalar else { return .unsupported }
          let p = storage.assumingMemoryBound(to: Self.self)
          p.pointee.resetSource()
          let result = source.applyNumber(
            Self.sourceAddress(storage),
            StreamSchema.wholeValueField,
            bytes,
            info
          )
          return result == .applied ? p.pointee.complete() : result
        },
        applyBoolean: { storage, _, value in
          guard source.shape == .scalar else { return .unsupported }
          let p = storage.assumingMemoryBound(to: Self.self)
          p.pointee.resetSource()
          let result = source.applyBoolean(
            Self.sourceAddress(storage),
            StreamSchema.wholeValueField,
            value
          )
          return result == .applied ? p.pointee.complete() : result
        },
        // A whole-value null is the source's to accept, so a strategy whose `Source` is optional
        // (`StreamOptionalConversion`) converts it like any other token. A source with no null of
        // its own answers `.unsupported`, which is what this schema answered before it forwarded.
        // A converted *member* never gets here on a null: its optional slot is cleared first.
        applyNull: { storage, field in
          guard field == StreamSchema.wholeValueField else { return .unsupported }
          let p = storage.assumingMemoryBound(to: Self.self)
          p.pointee.resetSource()
          let result = source.applyNull(Self.sourceAddress(storage), StreamSchema.wholeValueField)
          return result == .applied ? p.pointee.complete() : result
        },
        completedValue: source.shape == .scalar
          ? nil
          : _StreamCompletedValueHooks(
            source: source,
            begin: { storage in
              storage.assumingMemoryBound(to: Self.self).pointee.resetSource()
              let address = Self.sourceAddress(storage)
              source.prepareRoot(address)
              return address
            },
            finish: { storage in storage.assumingMemoryBound(to: Self.self).pointee.complete() }
          )
      )
    }
  }
}

extension ConvertedPartial: StreamParseable {
  public typealias Partial = Self
}
