// Used only by converted containers; owns the source schema.
@usableFromInline
struct _StreamCompletedValueHooks: Sendable {
  @usableFromInline let source: StreamSchema
  @usableFromInline let begin: @Sendable (UnsafeMutableRawPointer) -> UnsafeMutableRawPointer
  @usableFromInline let finish: @Sendable (UnsafeMutableRawPointer) -> StreamApplyResult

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

/// Two-way conversion run once a member's JSON source value completes, via
/// `@StreamParseableMember(completedConversion:)`.
public protocol StreamCompletedValueConversion: SendableMetatype {
  associatedtype Source: StreamPartial & Sendable
  associatedtype Value: Sendable

  associatedtype ConversionError: Error

  /// Converts a completed, non-null `source` view (do not escape `source` without `LifetimeView`).
  /// Throwing reports `StreamSinkFailure.Reason.conversionFailed` and stores the error in `conversionError`.
#if !LifetimeView
  @unsafe
#endif
  static func convertToValue(_ source: borrowing Source.View) throws(ConversionError) -> Value

  /// Reconstructs a semantically equivalent `Source` from `value` without calling `convertToValue`.
  static func convertFromValue(_ value: Value) -> Source
}

extension StreamCompletedValueConversion {
  /// Runs `convertToValue` on `source`, assuming its closing JSON token has arrived.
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

/// Incremental `source` storage paired with the cached `value` or `conversionError` produced on completion.
/// A repeated key resets all three.
///
/// ```swift
/// // For a member annotated with completedConversion:
/// let received = partial.createdAt?.source
/// let converted = partial.createdAt?.value // nil until its source value completes
/// ```
public struct ConvertedPartial<Strategy: StreamCompletedValueConversion>:
  StreamPartial, StreamContainerPartial, Sendable
{
  // Underscored storage because `public private(set)` setters are inaccessible from `@inlinable`.
  @usableFromInline var _source: Strategy.Source
  @usableFromInline var _value: Strategy.Value?
  @usableFromInline var _conversionError: Strategy.ConversionError?

  @inlinable public var source: Strategy.Source { self._source }

  @inlinable public var value: Strategy.Value? { self._value }

  @inlinable public var conversionError: Strategy.ConversionError? { self._conversionError }

  public init() {
    self._source = Strategy.Source.streamInitialValue()
  }

  /// Creates a completed partial from `value` using only `convertFromValue`.
  public init(value: Strategy.Value) {
    self._source = Strategy.convertFromValue(value)
    self._value = value
  }

  /// Creates a partial by keeping `source` as given and running `convertToValue` once.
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

  // `@inlinable` so closures specialize `Strategy` in clients; out-of-module builds fetched generic
  // metadata per element (half of `[Date]` time). See PROGRESSION.md, "Landed: `ConvertedPartial`'s
  // schema is built in the client".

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
        // Delegates to `source` so optional sources (`StreamOptionalConversion`) convert null;
        // converted members clear their optional slot before reaching here.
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
