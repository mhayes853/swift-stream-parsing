/// Copy-initialises `slot` from `template`: one `initializeWithCopy` and nothing else.
///
/// `initialize(to:)` stages anything loadable on the stack, which past a few refcounted fields is
/// two bitwise copies and a witness call. `initialize(from:count:)` is `swift_arrayInitWithCopy`, a
/// runtime detour worth 7% on CITM's small elements. The thresholds fold per type and are measured:
/// 48 bytes instead of 128 cost CITM 4%, and past 1024 the bitwise move `_streamCopyOut` adds costs
/// more than the runtime's checks (Twitter full -4%). See PROGRESSION.md, "Landed: container
/// members open with one copy and no closure retain".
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

// A tail call into `T`'s `initializeWithCopy` witness, writing the indirect result.
//
// Deliberately unspecialised: specialised, it is the staged copy again, and
// `initialize(from:count:)` asks the metadata for its type descriptor before reaching the same
// witness. It returns rather than writing the slot because an unspecialised `slot.initialize(to:)`
// is a call into the standard library, through a temporary of its own.
#if !hasFeature(Embedded)
  @usableFromInline
  @inline(never)
  @_semantics("optimize.sil.specialize.generic.never")
  func _streamCopyOut<T>(_ template: UnsafePointer<T>) -> T {
    template.pointee
  }
#endif

/// Copy-initialises `.some` over a slot holding `nil`, from a template that is `.some`: the payload
/// through its own copy, then any tag bytes behind it. Copying the `Optional` whole goes through
/// `Optional`'s generic witness, which asks the payload's metadata for the case first. Relies on
/// the payload sitting at offset zero, as `_streamMaterializeOptional` does.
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
