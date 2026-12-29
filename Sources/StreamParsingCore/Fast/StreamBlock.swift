// A block of elements a `StreamArray` fills and seals. A `ManagedBuffer`, so one allocation, not
// two; a reference type, so copying the array is one retain per block; and a non-generic header,
// which would otherwise make the element offset a metadata lookup wherever the block is reached
// unspecialized. See PROGRESSION.md, "The open element moves into the storage".
@usableFromInline
struct StreamBlockHeader {
  // The number of initialised slots, which `deinit` destroys.
  @usableFromInline var count: Int
  // Stored because `ManagedBuffer.capacity` reads it back through `malloc_size`. `Int32` leaves
  // room for `allTrivial` in a 16-byte header.
  @usableFromInline let capacity: Int32
  // Nonzero only when every initialised slot holds a trivial value (a scalar `StreamValue` case),
  // so `deinit` can skip the destroy. Any path that can store a non-trivial value must clear it.
  @usableFromInline var allTrivial: UInt32

  @usableFromInline
  init(count: Int, capacity: Int, allTrivial: Bool = false) {
    self.count = count
    self.capacity = Int32(capacity)
    self.allTrivial = allTrivial ? 1 : 0
  }
}

@usableFromInline
final class StreamBlock<Element>: ManagedBuffer<StreamBlockHeader, Element> {
  @inlinable
  static func make(capacity: Int, allTrivial: Bool = false) -> StreamBlock<Element> {
    // At least one slot is allocated, so the header records what was allocated, not what was asked.
    let slots = Swift.max(capacity, 1)
    let buffer = Self.create(minimumCapacity: slots) { _ in
      StreamBlockHeader(count: 0, capacity: slots, allTrivial: allTrivial)
    }
    return unsafeDowncast(buffer, to: StreamBlock<Element>.self)
  }

  deinit {
    // `allTrivial` is loaded straight from the object, right after its 16-byte header:
    // `headerPointer` calls `ManagedBuffer.firstElementAddress` and `self.header` pays
    // `swift_beginAccess`.
    guard !_isPOD(Element.self) else { return }
    #if arch(arm64) || arch(x86_64)
      assert(
        UnsafeRawPointer(self.headerPointer)
          == UnsafeRawPointer(Unmanaged.passUnretained(self).toOpaque()) + 16
      )
      let allTrivialOffset = 16 + MemoryLayout<StreamBlockHeader>.offset(of: \.allTrivial)!
      let allTrivial = UnsafeRawPointer(Unmanaged.passUnretained(self).toOpaque())
        .load(fromByteOffset: allTrivialOffset, as: UInt32.self)
      if allTrivial != 0 { return }
    #else
      if self.headerPointer.pointee.allTrivial != 0 { return }
    #endif
    self.withUnsafeMutablePointers { header, elements in
      Self.destroy(elements, count: header.pointee.count)
    }
  }

  // One counted `swift_arrayDestroy`: a generic class's `deinit` runs through value witnesses, and
  // a `move()` loop memmoved 1.19 MB per Twitter full parse. See PROGRESSION.md, "Block teardown:
  // `deinitialize(count:)`, not a `move()` loop".
  @inlinable
  static func destroy(_ elements: UnsafeMutablePointer<Element>, count: Int) {
    // Measured: destroying unconditionally cost the homogeneous double array 10%.
    guard !_isPOD(Element.self) else { return }
    elements.deinitialize(count: count)
  }

  // The element storage: a fixed offset from the object for its lifetime, as the frames require.
  @inlinable
  var base: UnsafeMutablePointer<Element> {
    self.withUnsafeMutablePointerToElements { $0 }
  }

  // Through the pointer, not `ManagedBuffer.header`: a stored class property read from outside its
  // module pays a dynamic `swift_beginAccess` even in release.
  @inlinable
  var headerPointer: UnsafeMutablePointer<StreamBlockHeader> {
    self.withUnsafeMutablePointerToHeader { $0 }
  }

  @inlinable
  var count: Int {
    get { self.headerPointer.pointee.count }
    set { self.headerPointer.pointee.count = newValue }
  }

  // Not `capacity`: `ManagedBuffer` owns that name for its `malloc_size` read.
  @inlinable
  var slotCapacity: Int { Int(self.headerPointer.pointee.capacity) }

  @inlinable
  func copy(count: Int, capacity: Int) -> StreamBlock<Element> {
    let trivial = !_isPOD(Element.self) && self.headerPointer.pointee.allTrivial != 0
    let copied = StreamBlock<Element>.make(capacity: capacity, allTrivial: trivial)
    if trivial {
      UnsafeMutableRawPointer(copied.base).copyMemory(
        from: UnsafeRawPointer(self.base), byteCount: count &* MemoryLayout<Element>.stride
      )
    } else {
      copied.base.initialize(from: self.base, count: count)
    }
    copied.count = count
    return copied
  }

  // Only for a block nothing else references: this one is left empty.
  @inlinable
  func moved(count: Int, capacity: Int) -> StreamBlock<Element> {
    let trivial = !_isPOD(Element.self) && self.headerPointer.pointee.allTrivial != 0
    let moved = StreamBlock<Element>.make(capacity: capacity, allTrivial: trivial)
    if trivial {
      UnsafeMutableRawPointer(moved.base).copyMemory(
        from: UnsafeRawPointer(self.base), byteCount: count &* MemoryLayout<Element>.stride
      )
    } else {
      moved.base.moveInitialize(from: self.base, count: count)
    }
    moved.count = count
    self.count = 0
    return moved
  }
}

// A shared block is immutable: `StreamArray` makes it unique before writing elements or header.
// `StreamArray` asserts `Sendable` on the same grounds.
extension StreamBlock: @unchecked Sendable where Element: Sendable {}
