// Owns a template value for its schema's lifetime (cached schemas can be evicted, so leaking is
// unsound). Closures capture only its raw pointer to avoid a load and retain/release per element.
public final class _StreamTemplateStorage: @unchecked Sendable {
  @usableFromInline let pointer: UnsafeMutableRawPointer
  @usableFromInline let destroy: @Sendable (UnsafeMutableRawPointer) -> Void

  @usableFromInline
  init(
    pointer: UnsafeMutableRawPointer,
    destroy: @escaping @Sendable (UnsafeMutableRawPointer) -> Void
  ) {
    self.pointer = pointer
    self.destroy = destroy
    #if DEBUG && !hasFeature(Embedded)
      _streamTemplateCounters.opened()
    #endif
  }

  deinit {
    self.destroy(self.pointer)
    #if DEBUG && !hasFeature(Embedded)
      _streamTemplateCounters.closed()
    #endif
  }
}

// Allocates `value` once at a stable address so element closures avoid generic metadata cache locks
// and extra value copies per open.
@inlinable
public func _streamOwnedTemplate<T>(_ value: T) -> _StreamTemplateStorage {
  let template = UnsafeMutablePointer<T>.allocate(capacity: 1)
  template.initialize(to: value)
  return _StreamTemplateStorage(pointer: UnsafeMutableRawPointer(template)) { raw in
    let typed = raw.assumingMemoryBound(to: T.self)
    typed.deinitialize(count: 1)
    typed.deallocate()
  }
}

extension _StreamTemplateStorage {
  // Builders bind this raw pointer to a local and capture it, never `self`.
  @inlinable
  public func address<T>(as type: T.Type) -> UnsafePointer<T> {
    UnsafePointer(self.pointer.assumingMemoryBound(to: T.self))
  }
}

#if DEBUG && !hasFeature(Embedded)
  // Test-only: `StreamSchemaLifetimeTests` asserts repeated streams do not grow the live count.
  final class _StreamTemplateCounters: @unchecked Sendable {
    private let counts = _StreamLock((live: 0, total: 0))

    func opened() {
      self.counts.withLock {
        $0.live += 1
        $0.total += 1
      }
    }
    func closed() { self.counts.withLock { $0.live -= 1 } }
    var value: (live: Int, total: Int) { self.counts.withLock { $0 } }
  }

  let _streamTemplateCounters = _StreamTemplateCounters()

  public var _streamTemplateStorageCounts: (live: Int, total: Int) { _streamTemplateCounters.value }
#endif

// Boxing the prepare closure lets the sink borrow it via a guaranteed reference instead of copying
// from pointer memory (which retained/released per open and emitted a reabstraction thunk).
// PROGRESSION.md, "Landed: container members open with one copy and no closure retain".
@usableFromInline
final class _StreamFieldPrepareBox: @unchecked Sendable {
  @usableFromInline let body: StreamFieldPrepare

  init(_ body: @escaping StreamFieldPrepare) { self.body = body }

  static func retained(_ body: @escaping StreamFieldPrepare) -> UnsafeRawPointer {
    UnsafeRawPointer(Unmanaged.passRetained(_StreamFieldPrepareBox(body)).toOpaque())
  }

  static func release(_ bits: UnsafeRawPointer) {
    Unmanaged<_StreamFieldPrepareBox>.fromOpaque(bits).release()
  }
}
