// MARK: - Conversion protocols

extension String: StreamStringConvertible {
  public static func streamInitialValue() -> Self { "" }

  // From 32 bytes, SIMD-validate and copy via `UTF8Span` (814 -> 2821 MB/s on LLM strings, x86_64)
  // because `String(decoding:)` drops to byte-by-byte after the first non-ASCII byte; below 32 the
  // check overhead loses. Invalid input still falls through to repairing decode.
  @discardableResult
  public mutating func streamAppend(utf8 bytes: Span<UInt8>, info: StringInfo) -> StreamApplyResult {
    guard !bytes.isEmpty else { return .applied }
    if bytes.count >= 32, #available(macOS 26.0, iOS 26.0, tvOS 26.0, watchOS 26.0, visionOS 26.0, *) {
      // `UTF8Span(unchecked:)` without `isKnownASCII` marks the String non-ASCII (4 KB
      // `utf16.count`: 0.12 µs vs 7.4 µs). Early-exit scan avoids a ~3% LLM regression from OR-scan.
      let isASCII = bytes.withUnsafeBytes { raw in
        let base = raw.baseAddress!
        let count = raw.count
        var at = 0
        while at &+ 16 < count {
          if streamVectorContainsNonASCII(base.loadUnaligned(fromByteOffset: at, as: SIMD16<UInt8>.self)) {
            return false
          }
          at &+= 16
        }
        return !streamVectorContainsNonASCII(
          base.loadUnaligned(fromByteOffset: count &- 16, as: SIMD16<UInt8>.self)
        )
      }
      if isASCII || info.flags.contains(.validatedUTF8) {
        self.append(contentsOf: String(copying: UTF8Span(unchecked: bytes, isKnownASCII: isASCII)))
        return .applied
      }
      let isValid = bytes.withUnsafeBytes { raw in
        streamValidateUTF8(base: raw.baseAddress!, from: 0, to: raw.count)
      }
      if isValid {
        self.append(contentsOf: String(copying: UTF8Span(unchecked: bytes)))
        return .applied
      }
    }
    bytes.withUnsafeBufferPointer { buffer in
      self += String(decoding: buffer, as: UTF8.self)
    }
    return .applied
  }
}

extension Bool: StreamBooleanConvertible, StreamInitializable {
  public static func streamInitialValue() -> Self { false }

  public init(streamParsingBoolean value: Bool) {
    self = value
  }
}

extension Optional: StreamNullable, StreamInitializable {
  public static func streamNullValue() -> Self { nil }
  public static func streamInitialValue() -> Self { nil }
}

extension Array: StreamInitializable {
  public static func streamInitialValue() -> Self { [] }
}

// Not `@inlinable`: protocol extension defaults specialize for concrete conformers.
extension StreamInitializable where Self: AdditiveArithmetic {
  public static func streamInitialValue() -> Self { .zero }
}

// `Partial` defaults to `Self`, supplied by the `where Partial == Self` extension.

extension Int: StreamNumberConvertible, StreamInitializable, StreamPartial, StreamParseable {}
extension Int8:
  StreamNumberConvertible, StreamInitializable, StreamPartial, StreamParseable
{}
extension Int16:
  StreamNumberConvertible, StreamInitializable, StreamPartial, StreamParseable
{}
extension Int32:
  StreamNumberConvertible, StreamInitializable, StreamPartial, StreamParseable
{}
extension Int64:
  StreamNumberConvertible, StreamInitializable, StreamPartial, StreamParseable
{}
extension UInt:
  StreamNumberConvertible, StreamInitializable, StreamPartial, StreamParseable
{}
extension UInt8:
  StreamNumberConvertible, StreamInitializable, StreamPartial, StreamParseable
{}
extension UInt16:
  StreamNumberConvertible, StreamInitializable, StreamPartial, StreamParseable
{}
extension UInt32:
  StreamNumberConvertible, StreamInitializable, StreamPartial, StreamParseable
{}
extension UInt64:
  StreamNumberConvertible, StreamInitializable, StreamPartial, StreamParseable
{}
extension Double:
  StreamFastFloatConvertible, StreamInitializable, StreamPartial, StreamParseable
{}
extension Float:
  StreamFastFloatConvertible, StreamInitializable, StreamPartial, StreamParseable
{}
// Float16 is absent on Intel macOS and Mac Catalyst (matching stdlib).
#if !((os(macOS) || targetEnvironment(macCatalyst)) && arch(x86_64))
  @available(macOS 11.0, iOS 14.0, tvOS 14.0, watchOS 7.0, *)
  extension Float16:
    StreamFastFloatConvertible, StreamInitializable, StreamPartial, StreamParseable
  {}
#endif

// Float80 exists where x86 long double is extended precision (matching stdlib).
#if (arch(i386) || arch(x86_64)) && !(os(Windows) || os(Android))
  #if !hasFeature(Embedded) || os(Linux) || os(macOS) || os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
    extension Float80:
      StreamFastFloatConvertible, StreamInitializable, StreamPartial, StreamParseable
    {}
  #endif
#endif

extension String: StreamPartial {}
extension Bool: StreamPartial, StreamParseable {}

// `Array` is not a parse target: writing through raw pointers would alias CoW buffers.

extension StreamDictionary: StreamPartial, StreamContainerPartial
where Value: StreamPartial {
  // `@inlinable` so `enterKey` specializes `_openValue(forKey:copyingSome:)` in clients.
  @inlinable
  public static var streamSchema: StreamSchema {
    StreamSchemaCache.shared.schema(for: Self.self) {
      _streamDictionarySchema(Value.self, value: Value.streamDictionaryValueSchema)
    }
  }

  // Constructed, not copied: see `StreamArray._streamOpensByConstruction`.
  @inlinable
  public static var _streamOpensByConstruction: Bool { true }
}

// `init()` is a few inline stores, avoiding generic value-witness template copies on every opened
// array.
extension StreamArray where Element: StreamPartial {
  @inlinable
  public static var _streamOpensByConstruction: Bool { true }
}

// Values wider than `UInt64` arrive flagged overflowed and re-scan the token.

@available(StreamParsing128BitIntegers, *)
extension Int128:
  StreamNumberConvertible, StreamInitializable, StreamPartial, StreamParseable
{}

@available(StreamParsing128BitIntegers, *)
extension UInt128:
  StreamNumberConvertible, StreamInitializable, StreamPartial, StreamParseable
{}

// MARK: - String

extension String: StreamParseable {
  public typealias Partial = StreamString

  public var streamPartialValue: StreamString {
    StreamString(self)
  }

  // Spelled out so `init(orInitial:)` avoids double-decoding via the `StreamInitializable` blanket.
  public init?(streamPartial: StreamString) {
    self.init(streamPartial)
  }

  @_disfavoredOverload
  public init(orInitial partial: StreamString) {
    self.init(partial)
  }
}

// MARK: - Array

// `@inlinable` here (and on `InlineArray`/`Tagged`) so clients specialize element conversion;
// unspecialized conversion of 2,000 doubles cost ~470 ns/element (16x parse).
extension Array: StreamParseable where Element: StreamParseable {
  public typealias Partial = StreamArray<Element.Partial>

  @inlinable
  public var streamPartialValue: StreamArray<Element.Partial> {
    StreamArray(self.lazy.map(\.streamPartialValue))
  }

  // Failing an element fails the array rather than silently truncating it.
  @inlinable
  public init?(streamPartial: StreamArray<Element.Partial>) {
    self.init()
    self.reserveCapacity(streamPartial.count)
    for element in streamPartial {
      guard let value = Element(streamPartial: element) else { return nil }
      self.append(value)
    }
  }

  // Member-wise: the blanket fallback would return `[]` if only the last element was incomplete.
  @inlinable
  @_disfavoredOverload
  public init(orInitial partial: StreamArray<Element.Partial>) {
    self.init()
    self.reserveCapacity(partial.count)
    for element in partial {
      self.append(Element(orInitial: element))
    }
  }
}

// MARK: - Dictionary

// `StreamDictionary` keeps stable element addresses; `Dictionary` relocates on insertion.
extension Dictionary: StreamParseable where Key == String, Value: StreamParseable {
  public typealias Partial = StreamDictionary<Value.Partial>

  @inlinable
  public var streamPartialValue: StreamDictionary<Value.Partial> {
    var partial = StreamDictionary<Value.Partial>()
    for key in self.keys.sorted() {
      partial.updateValue(self[key]!.streamPartialValue, forKey: key)
    }
    return partial
  }

  @inlinable
  public init?(streamPartial: StreamDictionary<Value.Partial>) {
    self.init(minimumCapacity: streamPartial.count)
    for (key, value) in streamPartial {
      guard let value = Value(streamPartial: value) else { return nil }
      self[key] = value
    }
  }

  // Member-wise: the blanket fallback would return `[:]`.
  @inlinable
  @_disfavoredOverload
  public init(orInitial partial: StreamDictionary<Value.Partial>) {
    self.init(minimumCapacity: partial.count)
    for (key, value) in partial {
      self[key] = Value(orInitial: value)
    }
  }
}

// MARK: - Optional

extension Optional: StreamParseable where Wrapped: StreamParseable {
  public typealias Partial = Wrapped.Partial?

  @inlinable
  public var streamPartialValue: Wrapped.Partial? {
    switch self {
    case .none: nil
    case .some(let wrapped): wrapped.streamPartialValue
    }
  }

  // Absent is `nil`, but an incomplete `.some` fails so truncation isn't conflated with omission.
  @inlinable
  public init?(streamPartial: Wrapped.Partial?) {
    switch streamPartial {
    case .none:
      self = .none
    case .some(let partial):
      guard let value = Wrapped(streamPartial: partial) else { return nil }
      self = .some(value)
    }
  }

  @inlinable
  @_disfavoredOverload
  public init(orInitial partial: Wrapped.Partial?) {
    self = partial.map { Wrapped(orInitial: $0) }
  }
}

// Materializes before delegating via offset-zero payload layout, while whole-value null clears.
extension Optional: StreamPartial where Wrapped: StreamPartial {
  // Cached to avoid per-stream closure allocations; `Wrapped.streamSchema` is captured once.
  public static var streamSchema: StreamSchema {
    StreamSchemaCache.shared.schema(for: Self.self) { Self._streamOptionalRootSchemaBody() }
  }

  static func _streamOptionalRootSchemaBody() -> StreamSchema {
    let wrapped = Wrapped.streamSchema
    // Leave `matchField` nil when `wrapped` ignores keys.
    let delegated: @Sendable (Span<UInt8>) -> Int32 = { key in wrapped.matchField(key) }
    let matchField: (@Sendable (Span<UInt8>) -> Int32)? = wrapped.ignoresKeys ? nil : delegated
    let recognition: (@Sendable (UnsafeMutableRawPointer, StreamFieldID) -> Void)?
    if let recognized = wrapped.onFieldRecognized {
      recognition = { storage, field in
        _streamMaterializeOptional(storage, as: Wrapped.self)
        recognized(storage, field)
      }
    } else {
      recognition = nil
    }
    return StreamSchema(
      shape: wrapped.shape,
      prepareRoot: { storage in
        _streamMaterializeOptional(storage, as: Wrapped.self)
        wrapped.prepareRoot(storage)
      },
      matchField: matchField,
      onFieldRecognized: recognition,
      applyString: { storage, field, bytes, info in
        _streamMaterializeOptional(storage, as: Wrapped.self)
        return wrapped.applyString(storage, field, bytes, info)
      },
      applyNumber: { storage, field, bytes, info in
        _streamMaterializeOptional(storage, as: Wrapped.self)
        return wrapped.applyNumber(storage, field, bytes, info)
      },
      applyBoolean: { storage, field, value in
        _streamMaterializeOptional(storage, as: Wrapped.self)
        return wrapped.applyBoolean(storage, field, value)
      },
      // Clear only for whole-value nulls; object field nulls delegate to `wrapped`.
      applyNull: { storage, field in
        guard field != StreamSchema.wholeValueField else {
          storage.assumingMemoryBound(to: Wrapped?.self).pointee = nil
          return .applied
        }
        _streamMaterializeOptional(storage, as: Wrapped.self)
        return wrapped.applyNull(storage, field)
      },
      enterField: { storage, field in
        _streamMaterializeOptional(storage, as: Wrapped.self)
        return wrapped.enterField(storage, field)
      },
      // Frames above belong to `wrapped`, so child and reentry ownership forward to it.
      children: wrapped.children,
      enterFieldOwner: wrapped.enterFieldOwner ?? wrapped,
      appendElement: { storage, index in
        _streamMaterializeOptional(storage, as: Wrapped.self)
        return wrapped.appendElement(storage, index)
      },
      enterKey: { storage, key in
        _streamMaterializeOptional(storage, as: Wrapped.self)
        return wrapped.enterKey(storage, key)
      },
      elementSchema: wrapped.elementSchema,
      elementStride: wrapped.elementStride,
      elementKind: wrapped.elementKind,
      elementOptional: wrapped.elementOptional,
      // Fixed SIMD/InlineArray roots write through the offset-zero payload once `prepareRoot` runs.
      leafRoute: wrapped.leafRoute.fixedSIMDLaneCount != 0 || wrapped.leafRoute == .inlineArray
        ? wrapped.leafRoute
        : .generic,
      fixedElementCount: wrapped.fixedElementCount,
      // `prepareRoot` materializes before any frame push, so field-table stores need no wrapper.
      fields: wrapped.fields,
      completedValue: wrapped.completedValue,
      // Dynamic `StreamValue?` payload sits at offset zero once `prepareRoot` runs.
      dynamicValue: wrapped.isDynamicValue
    )
  }
}

// Containers already open optional slots, so only `applyNull` is wrapped; per-token materialization
// cost 2.4x. See PROGRESSION.md, "Optional elements: open the slot, copy the closures".
extension Optional where Wrapped: StreamPartial {
  @inlinable
  public static var streamArrayElementSchema: StreamSchema {
    StreamSchemaCache.shared.schema(for: Self.self, usage: .arrayElement) {
      _streamOptionalElementSchema(Wrapped.self, base: Wrapped.streamSchema)
    }
  }

  // For `T??` this produces `.some(.some(...))` so element schemas writing through the inner
  // payload never hit `nil`.
  @inlinable
  public static func streamInitialArrayElement() -> Self {
    .some(Wrapped.streamInitialArrayElement())
  }
}

extension Optional: StreamContainerPartial where Wrapped: StreamContainerPartial {
  @inlinable
  public static var streamObjectMemberSchema: StreamSchema {
    Wrapped.streamObjectMemberSchema
  }

  @inlinable
  public static var _streamObjectMemberPrepare: StreamFieldPrepare? {
    { storage, capacity in
      _streamMaterializeOptional(storage, as: Wrapped.self)
      Wrapped._streamObjectMemberPrepare?(storage, capacity)
    }
  }
}
