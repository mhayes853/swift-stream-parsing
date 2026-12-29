import StreamParsingCore

// A macro sees only a property type's syntax, so generated code emits every field into every apply
// switch and overloads sort it out: the constrained one applies, and the unconstrained one's
// `.unsupported` reaches the sink as a type mismatch. Dead combinations optimize away.

@inlinable
@inline(__always)
public func _streamApply<T: StreamStringConvertible>(
  _ value: inout T, utf8 bytes: Span<UInt8>, info: StringInfo
) -> StreamApplyResult {
  value.streamAppend(utf8: bytes, info: info)
}

@inlinable
@inline(__always)
public func _streamApply(
  _ value: inout StreamString, utf8 bytes: Span<UInt8>, info: StringInfo, initialCapacity: Int
) -> StreamApplyResult {
  if info.flags.contains(.begin) { value.streamReserve(utf8ByteCount: initialCapacity) }
  return value.streamAppend(utf8: bytes, info: info)
}

// A `String` member (`partialStrings: .string`) sits on the closure route, with no table entry to
// reserve for it, so the call carrying `.begin` does.
@inlinable
@inline(__always)
public func _streamApply(
  _ value: inout String, utf8 bytes: Span<UInt8>, info: StringInfo, initialCapacity: Int
) -> StreamApplyResult {
  if info.flags.contains(.begin) { value.reserveCapacity(initialCapacity) }
  return value.streamAppend(utf8: bytes, info: info)
}

@_disfavoredOverload
@inlinable
@inline(__always)
public func _streamApply<T>(
  _ value: inout T, utf8 bytes: Span<UInt8>, info: StringInfo, initialCapacity: Int
) -> StreamApplyResult { .unsupported }

@_disfavoredOverload
@inlinable
@inline(__always)
public func _streamApply<T>(
  _ value: inout T, utf8 bytes: Span<UInt8>, info: StringInfo
) -> StreamApplyResult {
  .unsupported
}

@inlinable
@inline(__always)
public func _streamApply<T: StreamNumberConvertible>(
  _ value: inout T, bytes: Span<UInt8>, info: NumberInfo
) -> StreamApplyResult {
  guard let parsed = T(streamParsing: bytes, info: info) else { return .unsupported }
  value = parsed
  return .applied
}

@_disfavoredOverload
@inlinable
@inline(__always)
public func _streamApply<T>(
  _ value: inout T, bytes: Span<UInt8>, info: NumberInfo
) -> StreamApplyResult {
  .unsupported
}

@inlinable
@inline(__always)
public func _streamApply<T: StreamBooleanConvertible>(
  _ value: inout T, boolean: Bool
) -> StreamApplyResult {
  value = T(streamParsingBoolean: boolean)
  return .applied
}

@_disfavoredOverload
@inlinable
@inline(__always)
public func _streamApply<T>(_ value: inout T, boolean: Bool) -> StreamApplyResult { .unsupported }

@inlinable
@inline(__always)
public func _streamApplyNull<T: StreamNullable>(_ value: inout T) -> StreamApplyResult {
  value = T.streamNullValue()
  return .applied
}

@_disfavoredOverload
@inlinable
@inline(__always)
public func _streamApplyNull<T>(_ value: inout T) -> StreamApplyResult { .unsupported }
