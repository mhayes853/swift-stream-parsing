// Size-dispatched copy-init avoiding stack staging above 128 B and `swift_arrayInitWithCopy`
// overhead below 1024 B (worth 7% on CITM). See PROGRESSION.md, "Landed: container members open
// with one copy and no closure retain".
@inlinable
@inline(__always)
public func _streamCopyInitialize<T>(_ slot: UnsafeMutablePointer<T>, from template: UnsafePointer<T>) {
  if MemoryLayout<T>.size > 1024 {
    slot.initialize(from: template, count: 1)
  } else if MemoryLayout<T>.size > 128 {
    #if hasFeature(Embedded)
      // Embedded Swift has no unspecialised generics to call.
      slot.initialize(from: template, count: 1)
    #else
      slot.initialize(to: _streamCopyOut(template))
    #endif
  } else {
    slot.initialize(to: template.pointee)
  }
}

// Deliberately unspecialised tail call to `T`'s `initializeWithCopy` witness, avoiding both
// specialised stack staging and `initialize(from:count:)`'s type-descriptor lookup. Returns `T`
// directly because unspecialised `slot.initialize(to:)` routes through an extra stdlib temporary.
#if !hasFeature(Embedded)
  @usableFromInline
  @inline(never)
  @_semantics("optimize.sil.specialize.generic.never")
  func _streamCopyOut<T>(_ template: UnsafePointer<T>) -> T {
    template.pointee
  }
#endif

// Copy-initialises `.some` over a `nil` slot via the payload's own copy plus trailing tag bytes,
// bypassing `Optional`'s generic witness. Relies on single-payload enum layout (payload at offset 0).
@inlinable
@inline(__always)
public func _streamCopyInitializeSome<T>(
  _ slot: UnsafeMutablePointer<T?>, from template: UnsafePointer<T?>
) {
  let raw = UnsafeMutableRawPointer(slot)
  let source = UnsafeRawPointer(template)
  _streamCopyInitialize(raw.assumingMemoryBound(to: T.self), from: source.assumingMemoryBound(to: T.self))
  // Zero for a payload with extra inhabitants: writing it made the optional `.some`.
  let tagBytes = MemoryLayout<T?>.size &- MemoryLayout<T>.size
  if tagBytes > 0 {
    (raw + MemoryLayout<T>.size).copyMemory(from: source + MemoryLayout<T>.size, byteCount: tagBytes)
  }
}
