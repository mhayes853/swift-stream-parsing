// swiftlint:disable identifier_name
// Everything here is underscored macro-support API: public because generated code in client
// modules must reach it, underscored because nothing else should.
import StreamParsingCore

// A macro sees only a property type's syntax, so overload pairs resolve the rest. Overloads resolve
// where a generic is *written*, so element and value schemas are built by `_streamSchema(for:)` at
// the call site, where the macro wrote a concrete type.

// MARK: - Schema for a concrete type

@inlinable
public func _streamSchema<T: StreamParseableObject>(for type: T.Type) -> StreamSchema {
  T.streamSchema
}

// A fixed-width SIMD value is syntactically a generic type but semantically an array-shaped
// container.
@_disfavoredOverload
@inlinable
public func _streamSchema<T: StreamContainerPartial>(for type: T.Type) -> StreamSchema {
  T.streamObjectMemberSchema
}

// Delegates to the core's scalar constructors, which root conformances also use, so a type cannot
// be described one way as a field and another as a root.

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

// An element one optional deeper than the optional container builders unwrap: the macro peels a
// single layer, so `[T??]` reaches here with `Optional<T>`, whose root schema materialises before
// each write.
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

// Called once per field per schema build, and the field table owns the result, so it outlives every
// frame that borrows it. Reading `T.streamSchema` in the entry allocated one per container
// occurrence.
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

// Partial members are optional, so a value has to exist before it can be appended to.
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

// A member two optionals deep: without these it fell to the disfavoured catch-alls and every value
// was a mismatch. Applied through `Optional<T>`'s root schema, which materialises before it writes,
// at the inner optional's address: the offset-zero payload the frame entry helpers rely on.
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

// The capacity is a first-chunk hint for a `StreamString` member; a nested one goes without it.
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

// Mirrors `_streamApply`'s overload structure, so classification matches application. The `prepare`
// closures capture nothing; the capacity arrives from the entry.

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

// No built-in container spelling: resolve through the actual partial storage type, which covers
// aliases, generic spelling and user-defined containers.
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

// A converted partial is a container to the type system, since its source may be one, but a scalar
// source is applied through the partial's own schema: the container route above would reject the
// string a `URL` member receives.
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

// Scalars are applied through the value's own schema at the member's address, which is what
// `delegated` means, and the sink enters its containers from the same entry. An optional member
// goes through `Optional`'s root schema, so a whole-value null clears it to `nil` rather than
// writing `.null`.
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

// A type none of the protocols describe stays on the closures.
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

// A `String` member has no table kind, so the hint rides on its apply closure instead (see
// `_streamApply(_:utf8:initialCapacity:)`); the route only has to stay `.custom`.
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

// Overload resolution sees through aliases the macro cannot, so these, not the macro, keep an
// annotation on a scalar or object from silently becoming a no-op.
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
