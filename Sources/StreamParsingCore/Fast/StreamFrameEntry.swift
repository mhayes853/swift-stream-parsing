// Macro-generated helpers that rely on single-payload `Optional` storing its payload at offset 0
// (key paths for `MemoryLayout.offset(of:)` are unavailable in Embedded Swift).

// Returns a raw address rather than `T.View?` to avoid a Swift 6.3
// PredictableDeadAllocationElimination crash; callers form the concrete view with
// `_overrideLifetime`.
@inlinable
public func _streamMemberAddress<T: StreamPartial>(
  _ value: UnsafeMutablePointer<T?>
) -> UnsafeMutableRawPointer? {
  value.pointee == nil ? nil : UnsafeMutableRawPointer(value)
}

@inlinable
public func _streamMemberAddress<T: StreamPartial>(
  _ value: UnsafeMutablePointer<T>
) -> UnsafeMutableRawPointer? {
  UnsafeMutableRawPointer(value)
}

// Conformed to by `Optional` alone, so a schema builder can ask whether a slot's type is itself
// optional -- the one case where an opened slot can still be `nil` one level down.
@usableFromInline
protocol _StreamOptionalMarker {}

extension Optional: _StreamOptionalMarker {}

@inlinable
public func _streamMaterializeOptional<Wrapped: StreamInitializable>(
  _ storage: UnsafeMutableRawPointer,
  as wrapped: Wrapped.Type
) {
  let pointer = storage.assumingMemoryBound(to: Wrapped?.self)
  // Initialized over, not assigned: `nil` owns nothing, and assigning destroys it out of line for
  // every member opened.
  if pointer.pointee == nil { pointer.initialize(to: Wrapped.streamInitialValue()) }
}

// A single-property wrapper stores it at offset zero, so the wrapped schema applies to the
// wrapper's address; the same class of assumption as above. The size check is a debug tripwire.
@inlinable
public func _streamWrapperSchema<Wrapper, Wrapped: StreamPartial>(
  _ wrapper: Wrapper.Type,
  wrapping wrapped: Wrapped.Type
) -> StreamSchema {
  assert(MemoryLayout<Wrapper>.size == MemoryLayout<Wrapped>.size)
  return Wrapped.streamSchema
}
