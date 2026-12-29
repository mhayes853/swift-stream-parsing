// swiftlint:disable identifier_name
// Underscored macro-support SPI: public so generated code in client modules can reach it.
import StreamParsingCore

// Overload pairs resolve what syntax-only macros cannot, at the call site where the macro writes a
// concrete type.

// MARK: - Schema for a concrete type

@inlinable
public func _streamSchema<T: StreamParseableObject>(for type: T.Type) -> StreamSchema {
  T.streamSchema
}

// Fixed-width SIMD is syntactically generic but semantically an array-shaped container.
@_disfavoredOverload
@inlinable
public func _streamSchema<T: StreamContainerPartial>(for type: T.Type) -> StreamSchema {
  T.streamObjectMemberSchema
}

// Delegates to core's scalar constructors so field and root schemas stay identical.

@inlinable
public func _streamSchema<T: StreamNumberConvertible>(for type: T.Type) -> StreamSchema {
  _streamNumberSchema(T.self)
}

@inlinable
public func _streamSchema<T: StreamStringConvertible>(for type: T.Type) -> StreamSchema {
  _streamStringSchema(T.self)
}

@inlinable
public func _streamSchema<T: StreamBooleanConvertible>(for type: T.Type) -> StreamSchema {
  _streamBooleanSchema(T.self)
}

// Handles `[T??]`: the macro peels one optional layer, leaving `Optional<T>` whose root schema
// materializes before each write.
@inlinable
public func _streamSchema<T: StreamPartial>(for type: Optional<T>.Type) -> StreamSchema {
  Optional<T>.streamSchema
}

@_disfavoredOverload
@inlinable
public func _streamSchema<T>(for type: T.Type) -> StreamSchema {
  StreamSchema(shape: .scalar)
}

// MARK: - Hoisted container schemas

// Built once per schema and owned by the field table; reading `T.streamSchema` per entry allocated
// on every container occurrence.
@inlinable
public func _streamObjectMemberSchema<T: StreamContainerPartial>(for type: T.Type) -> StreamSchema? {
  T.streamObjectMemberSchema
}

@_disfavoredOverload
@inlinable
public func _streamObjectMemberSchema<T>(for type: T.Type) -> StreamSchema? {
  nil
}

// MARK: - Optional aware scalar application

@inlinable
public func _streamApply<T: StreamStringConvertible>(
  _ value: inout T?, utf8 bytes: Span<UInt8>, info: StringInfo
) -> StreamApplyResult {
  if value == nil { value = T.streamInitialValue() }
  return value!.streamAppend(utf8: bytes, info: info)
}

@inlinable
public func _streamApply(
  _ value: inout StreamString?, utf8 bytes: Span<UInt8>, info: StringInfo, initialCapacity: Int
) -> StreamApplyResult {
  if value == nil { value = StreamString() }
  if info.flags.contains(.begin) { value!.streamReserve(utf8ByteCount: initialCapacity) }
  return value!.streamAppend(utf8: bytes, info: info)
}

@inlinable
public func _streamApply(
  _ value: inout String?, utf8 bytes: Span<UInt8>, info: StringInfo, initialCapacity: Int
) -> StreamApplyResult {
  if value == nil { value = "" }
  if info.flags.contains(.begin) { value!.reserveCapacity(initialCapacity) }
  return value!.streamAppend(utf8: bytes, info: info)
}

@inlinable
public func _streamApply<T: StreamNumberConvertible>(
  _ value: inout T?, bytes: Span<UInt8>, info: NumberInfo
) -> StreamApplyResult {
  guard let parsed = T(streamParsing: bytes, info: info) else { return .unsupported }
  value = parsed
  return .applied
}

@inlinable
public func _streamApply<T: StreamBooleanConvertible>(
  _ value: inout T?, boolean: Bool
) -> StreamApplyResult {
  value = T(streamParsingBoolean: boolean)
  return .applied
}

// Handles `T??` members via `Optional<T>`'s root schema at the offset-zero payload address;
// without these, `T??` hit the disfavored catch-alls.
@inlinable
func _streamApplyThroughOptional<T: StreamPartial>(
  _ value: inout T??,
  _ body: (StreamSchema, UnsafeMutableRawPointer) -> StreamApplyResult
) -> StreamApplyResult {
  if value == nil { value = .some(T?.streamInitialValue()) }
  let schema = Optional<T>.streamSchema
  return withUnsafeMutablePointer(to: &value) { body(schema, UnsafeMutableRawPointer($0)) }
}

@inlinable
public func _streamApply<T: StreamPartial>(
  _ value: inout T??, utf8 bytes: Span<UInt8>, info: StringInfo
) -> StreamApplyResult {
  _streamApplyThroughOptional(&value) {
    $0.applyString($1, StreamSchema.wholeValueField, bytes, info)
  }
}

// Capacity hints apply only to direct `StreamString` members, not nested optionals.
@inlinable
public func _streamApply<T: StreamPartial>(
  _ value: inout T??, utf8 bytes: Span<UInt8>, info: StringInfo, initialCapacity: Int
) -> StreamApplyResult {
  _streamApply(&value, utf8: bytes, info: info)
}

@inlinable
public func _streamApply<T: StreamPartial>(
  _ value: inout T??, bytes: Span<UInt8>, info: NumberInfo
) -> StreamApplyResult {
  _streamApplyThroughOptional(&value) {
    $0.applyNumber($1, StreamSchema.wholeValueField, bytes, info)
  }
}

@inlinable
public func _streamApply<T: StreamPartial>(
  _ value: inout T??, boolean: Bool
) -> StreamApplyResult {
  _streamApplyThroughOptional(&value) { $0.applyBoolean($1, StreamSchema.wholeValueField, boolean) }
}

// MARK: - Field routes

// Mirrors `_streamApply`'s overloads so classification matches application. `prepare` closures are
// non-capturing.

@inlinable
public func _streamFieldRoute<T: StreamStringConvertible>(
  _ value: inout T?, schema: StreamSchema?
) -> _StreamFieldRoute {
  _streamStringFieldRoute(T.self, optional: true)
}

@inlinable
public func _streamFieldRoute<T: StreamStringConvertible>(
  _ value: inout T, schema: StreamSchema?
) -> _StreamFieldRoute {
  _streamStringFieldRoute(T.self, optional: false)
}

@inlinable
public func _streamFieldRoute<T: StreamNumberConvertible>(
  _ value: inout T?, schema: StreamSchema?
) -> _StreamFieldRoute {
  _StreamFieldRoute(_streamNumberFieldKind(T.self), optional: true)
}

@inlinable
public func _streamFieldRoute<T: StreamNumberConvertible>(
  _ value: inout T, schema: StreamSchema?
) -> _StreamFieldRoute {
  _StreamFieldRoute(_streamNumberFieldKind(T.self), optional: false)
}

@inlinable
public func _streamFieldRoute<T: StreamBooleanConvertible>(
  _ value: inout T?, schema: StreamSchema?
) -> _StreamFieldRoute {
  _StreamFieldRoute(_streamBooleanFieldKind(T.self), optional: true)
}

@inlinable
public func _streamFieldRoute<T: StreamBooleanConvertible>(
  _ value: inout T, schema: StreamSchema?
) -> _StreamFieldRoute {
  _StreamFieldRoute(_streamBooleanFieldKind(T.self), optional: false)
}

@inlinable
public func _streamFieldRoute<T: StreamParseableObject>(
  _ value: inout T?, schema: StreamSchema?
) -> _StreamFieldRoute {
  _StreamFieldRoute(
    .container, optional: true, schema: schema, prepare: _streamOptionalPrepare(T.self, then: T._streamObjectMemberPrepare)
  )
}

@inlinable
public func _streamFieldRoute<T: StreamParseableObject>(
  _ value: inout T, schema: StreamSchema?
) -> _StreamFieldRoute {
  _StreamFieldRoute(
    .container, optional: false, schema: schema, prepare: T._streamObjectMemberPrepare
  )
}

// Fallback for aliases, generic spellings, and user-defined containers.
@_disfavoredOverload
@inlinable
public func _streamFieldRoute<T: StreamContainerPartial>(
  _ value: inout T?, schema: StreamSchema?
) -> _StreamFieldRoute {
  _StreamFieldRoute(
    .container, optional: true, schema: schema, prepare: _streamOptionalPrepare(T.self, then: T._streamObjectMemberPrepare)
  )
}

@_disfavoredOverload
@inlinable
public func _streamFieldRoute<T: StreamContainerPartial>(
  _ value: inout T, schema: StreamSchema?
) -> _StreamFieldRoute {
  _StreamFieldRoute(
    .container, optional: false, schema: schema, prepare: T._streamObjectMemberPrepare
  )
}

// `ConvertedPartial` conforms to `StreamContainerPartial` for container sources, so route it
// explicitly as delegated or scalar sources (e.g. `URL`) fail.
@inlinable
public func _streamFieldRoute<Strategy>(
  _ value: inout ConvertedPartial<Strategy>?, schema: StreamSchema?
) -> _StreamFieldRoute {
  StreamParsingCore._streamDelegatedFieldRoute(&value)
}

@inlinable
public func _streamFieldRoute<Strategy>(
  _ value: inout ConvertedPartial<Strategy>, schema: StreamSchema?
) -> _StreamFieldRoute {
  StreamParsingCore._streamDelegatedFieldRoute(&value)
}

// Delegated so scalars apply through `StreamValue`'s schema and containers enter from the same
// entry; optional routes via `Optional` so null clears to `nil`.
@inlinable
public func _streamFieldRoute(
  _ value: inout StreamValue?, schema: StreamSchema?
) -> _StreamFieldRoute {
  _StreamFieldRoute(.delegated, optional: true, schema: Optional<StreamValue>.streamSchema)
}

@inlinable
public func _streamFieldRoute(
  _ value: inout StreamValue, schema: StreamSchema?
) -> _StreamFieldRoute {
  _StreamFieldRoute(.delegated, optional: false, schema: StreamValue.streamSchema)
}

@_disfavoredOverload
@inlinable
public func _streamFieldRoute<T>(_ value: inout T?, schema: StreamSchema?) -> _StreamFieldRoute {
  _StreamFieldRoute(.custom, optional: true)
}

@_disfavoredOverload
@inlinable
public func _streamFieldRoute<T>(_ value: inout T, schema: StreamSchema?) -> _StreamFieldRoute {
  _StreamFieldRoute(.custom, optional: false)
}

// MARK: - Field routes with a capacity

@inlinable
public func _streamFieldRoute(
  _ value: inout StreamString?, schema: StreamSchema?, initialCapacity: Int
) -> _StreamFieldRoute {
  _StreamFieldRoute(.streamString, optional: true, capacity: initialCapacity)
}

@inlinable
public func _streamFieldRoute(
  _ value: inout StreamString, schema: StreamSchema?, initialCapacity: Int
) -> _StreamFieldRoute {
  _StreamFieldRoute(.streamString, optional: false, capacity: initialCapacity)
}

@inlinable
public func _streamFieldRoute<Element>(
  _ value: inout StreamArray<Element>?, schema: StreamSchema?, initialCapacity: Int
) -> _StreamFieldRoute {
  _StreamFieldRoute(
    .container, optional: true, capacity: initialCapacity, schema: schema,
    prepare: { storage, capacity in
      let pointer = storage.assumingMemoryBound(to: StreamArray<Element>?.self)
      if pointer.pointee == nil {
        pointer.pointee = StreamArray(initialCapacity: Int(capacity))
      } else {
        pointer.pointee!.reserveCapacity(Int(capacity))
      }
    }
  )
}

@inlinable
public func _streamFieldRoute<Element>(
  _ value: inout StreamArray<Element>, schema: StreamSchema?, initialCapacity: Int
) -> _StreamFieldRoute {
  _StreamFieldRoute(
    .container, optional: false, capacity: initialCapacity, schema: schema,
    prepare: { storage, capacity in
      storage.assumingMemoryBound(to: StreamArray<Element>.self).pointee
        .reserveCapacity(Int(capacity))
    }
  )
}

@inlinable
public func _streamFieldRoute<Value>(
  _ value: inout StreamDictionary<Value>?, schema: StreamSchema?, initialCapacity: Int
) -> _StreamFieldRoute {
  _StreamFieldRoute(
    .container, optional: true, capacity: initialCapacity, schema: schema,
    prepare: { storage, capacity in
      let pointer = storage.assumingMemoryBound(to: StreamDictionary<Value>?.self)
      if pointer.pointee == nil {
        pointer.pointee = StreamDictionary(initialCapacity: Int(capacity))
      } else {
        pointer.pointee!.reserveCapacity(Int(capacity))
      }
    }
  )
}

@inlinable
public func _streamFieldRoute<Value>(
  _ value: inout StreamDictionary<Value>, schema: StreamSchema?, initialCapacity: Int
) -> _StreamFieldRoute {
  _StreamFieldRoute(
    .container, optional: false, capacity: initialCapacity, schema: schema,
    prepare: { storage, capacity in
      storage.assumingMemoryBound(to: StreamDictionary<Value>.self).pointee
        .reserveCapacity(Int(capacity))
    }
  )
}

// `String` has no table kind, so the hint rides on `_streamApply(_:utf8:info:initialCapacity:)`;
// the route stays `.custom`.
@inlinable
public func _streamFieldRoute(
  _ value: inout String?, schema: StreamSchema?, initialCapacity: Int
) -> _StreamFieldRoute {
  _StreamFieldRoute(.custom, optional: true)
}

@inlinable
public func _streamFieldRoute(
  _ value: inout String, schema: StreamSchema?, initialCapacity: Int
) -> _StreamFieldRoute {
  _StreamFieldRoute(.custom, optional: false)
}

// Overload resolution sees through type aliases, rejecting unsupported `initialCapacity:`
// annotations the macro cannot catch.
@available(
  *, unavailable,
  message: "@StreamParseableMember(initialCapacity:) is only supported on array, dictionary, and string properties."
)
@_disfavoredOverload
public func _streamFieldRoute<T>(
  _ value: inout T?, schema: StreamSchema?, initialCapacity: Int
) -> _StreamFieldRoute {
  _StreamFieldRoute(.custom, optional: true)
}

@available(
  *, unavailable,
  message: "@StreamParseableMember(initialCapacity:) is only supported on array, dictionary, and string properties."
)
@_disfavoredOverload
public func _streamFieldRoute<T>(
  _ value: inout T, schema: StreamSchema?, initialCapacity: Int
) -> _StreamFieldRoute {
  _StreamFieldRoute(.custom, optional: false)
}
