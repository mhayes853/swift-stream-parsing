// A block of elements a `StreamArray` fills and seals. A `ManagedBuffer`, so one allocation, not
// two; a reference type, so copying the array is one retain per block; and a non-generic header,
// which would otherwise make the element offset a metadata lookup wherever the block is reached
// unspecialized. See PROGRESSION.md, "The open element moves into the storage".
@usableFromInline
struct StreamBlockHeader {
  // The number of initialised slots and the count `deinit` destroys. The owning array makes the
  // block unique before changing either the elements or this header.
  @usableFromInline var count: Int
  // Stored rather than read back from `malloc_size` the way `ManagedBuffer.capacity` does.
  // `Int32` fits every block capacity (`maximumBlockShift` is 9, 512 slots) and leaves four bytes
  // in the 16-byte header for `allTrivial` with zero object-size growth.
  @usableFromInline let capacity: Int32
  // Nonzero only when every initialised slot in this block is known to hold a trivial value
  // (e.g., `.int`, `.double`, `.bool`, `.null` in `StreamBlock<StreamValue>`), so `deinit` can
  // return without calling `ManagedBuffer.firstElementAddress` or `swift_arrayDestroy`. Any path
  // that can store a non-trivial value clears this to 0.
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
    // Exit ahead of `withUnsafeMutablePointers`: calling it (or `headerPointer`, which lowers
    // through `withUnsafeMutablePointers`) invokes `ManagedBuffer.firstElementAddress`, while
    // `self.header` pays `swift_beginAccess`. Reading `allTrivial` directly from the header slot
    // immediately after the 16-byte HeapObject header takes one load and zero runtime calls on
    // every all-trivial `StreamValue` block.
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

  // Destroys the elements in place. A generic class's `deinit` is emitted once, generically, so
  // this runs through value witnesses however it is written. Measured: a `move()` loop lowered to
  // an alloca + take + destroy per element, 1.19 MB of memmove per Twitter full parse; keep the
  // counted form (one `swift_arrayDestroy`). See PROGRESSION.md.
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
  // module pays a dynamic `swift_beginAccess` even in release. The closure folds to the same fixed
  // offset arithmetic as `base`.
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

  /// A block holding copies of this block's first `count` elements, with room for `capacity`: the
  /// path a write into a shared block takes. The caller supplies its initialized element count.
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

  /// A block holding this block's first `count` elements, moved: this one is left empty. Only
  /// for a block nothing else references.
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
