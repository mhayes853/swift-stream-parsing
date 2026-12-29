/// Default ``StreamPartial/View`` returning a copy of the whole value at a storage address.
///
/// `~Escapable` and lifetime-checked with `LifetimeView`; otherwise unsafe and requires storage
/// to stay alive and unmoved for every access.
#if LifetimeView
public struct StreamPointerView<Value>: ~Copyable, ~Escapable {
  @usableFromInline let storage: UnsafeMutablePointer<Value>

  @inlinable
  @_lifetime(borrow storage)
  public init(_ storage: UnsafeMutableRawPointer) {
    self.storage = storage.assumingMemoryBound(to: Value.self)
  }

  @inlinable
  public var value: Value { self.storage.pointee }
}
#else
@unsafe
public struct StreamPointerView<Value>: ~Copyable {
  @usableFromInline let storage: UnsafeMutablePointer<Value>

  @inlinable
  public init(_ storage: UnsafeMutableRawPointer) {
    self.storage = storage.assumingMemoryBound(to: Value.self)
  }

  @inlinable
  public var value: Value { self.storage.pointee }
}
#endif

#if compiler(>=6.4)
extension StreamPointerView: Equatable where Value: Equatable {
  @inlinable
  public static func == (lhs: borrowing Self, rhs: borrowing Self) -> Bool {
    lhs.value == rhs.value
  }

  // So `view.count == 5` reads without an explicit `.value`.
  @inlinable
  public static func == (lhs: borrowing Self, rhs: Value) -> Bool { lhs.value == rhs }
}

extension StreamPointerView: Comparable where Value: Comparable {
  @inlinable
  public static func < (lhs: borrowing Self, rhs: borrowing Self) -> Bool {
    lhs.value < rhs.value
  }
}
#endif
