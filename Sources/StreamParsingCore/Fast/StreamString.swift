// Accumulates raw UTF-8 (64 B inline, then 512 B..8 KiB doubling immutable blocks on 512 B
// boundaries) and decodes on read. See PROGRESSION.md, "StreamString: bytes accumulate, `String` is
// a read".

@usableFromInline
struct StreamStringChunkHeader {
  @usableFromInline var count: Int
  @usableFromInline let capacity: Int
  // The tail's: the sealed blocks ahead of it, in order. Moved out when the tail seals, so no block
  // reaches itself.
  @usableFromInline var blocks: [StreamStringChunk]

  @usableFromInline
  init(count: Int, capacity: Int, blocks: [StreamStringChunk]) {
    self.count = count
    self.capacity = capacity
    self.blocks = blocks
  }
}

@usableFromInline
final class StreamStringChunk: ManagedBuffer<StreamStringChunkHeader, UInt8> {
  @inlinable
  static func make(capacity: Int, blocks: [StreamStringChunk]) -> StreamStringChunk {
    let buffer = Self.create(minimumCapacity: capacity) { _ in
      StreamStringChunkHeader(count: 0, capacity: capacity, blocks: blocks)
    }
    return unsafeDowncast(buffer, to: StreamStringChunk.self)
  }

  // Through the pointer, not `ManagedBuffer.header`: see `StreamBlock.headerPointer`.
  @inlinable
  var headerPointer: UnsafeMutablePointer<StreamStringChunkHeader> {
    self.withUnsafeMutablePointerToHeader { $0 }
  }

  @inlinable
  var bytes: UnsafeMutablePointer<UInt8> {
    self.withUnsafeMutablePointerToElements { $0 }
  }

  @inlinable
  var count: Int {
    get { self.headerPointer.pointee.count }
    set { self.headerPointer.pointee.count = newValue }
  }

  // Not `capacity`: `ManagedBuffer` owns that name for its `malloc_size` read.
  @inlinable
  var byteCapacity: Int { self.headerPointer.pointee.capacity }

  @inlinable
  var buffer: UnsafeBufferPointer<UInt8> {
    UnsafeBufferPointer(start: self.bytes, count: self.count)
  }

  @inlinable
  func takeBlocks() -> [StreamStringChunk] {
    var blocks = [StreamStringChunk]()
    swap(&blocks, &self.headerPointer.pointee.blocks)
    return blocks
  }
}

// Copies 0...64 non-overlapping bytes without `memmove` using overlapping head/tail loads that stay
// strictly inside `[source, source + count)` and `[destination, destination + count)`.
@inlinable
@inline(__always)
func streamCopyShortBytes(
  _ destination: UnsafeMutableRawPointer, _ source: UnsafeRawPointer, count: Int
) {
  if count >= 16 {
    let head0 = source.loadUnaligned(as: UInt64.self)
    let head1 = source.loadUnaligned(fromByteOffset: 8, as: UInt64.self)
    let tail0 = source.loadUnaligned(fromByteOffset: count &- 16, as: UInt64.self)
    let tail1 = source.loadUnaligned(fromByteOffset: count &- 8, as: UInt64.self)
    if count > 32 {
      let second0 = source.loadUnaligned(fromByteOffset: 16, as: UInt64.self)
      let second1 = source.loadUnaligned(fromByteOffset: 24, as: UInt64.self)
      let third0 = source.loadUnaligned(fromByteOffset: count &- 32, as: UInt64.self)
      let third1 = source.loadUnaligned(fromByteOffset: count &- 24, as: UInt64.self)
      destination.storeBytes(of: second0, toByteOffset: 16, as: UInt64.self)
      destination.storeBytes(of: second1, toByteOffset: 24, as: UInt64.self)
      destination.storeBytes(of: third0, toByteOffset: count &- 32, as: UInt64.self)
      destination.storeBytes(of: third1, toByteOffset: count &- 24, as: UInt64.self)
    }
    destination.storeBytes(of: head0, as: UInt64.self)
    destination.storeBytes(of: head1, toByteOffset: 8, as: UInt64.self)
    destination.storeBytes(of: tail0, toByteOffset: count &- 16, as: UInt64.self)
    destination.storeBytes(of: tail1, toByteOffset: count &- 8, as: UInt64.self)
  } else if count >= 8 {
    let head = source.loadUnaligned(as: UInt64.self)
    let tail = source.loadUnaligned(fromByteOffset: count &- 8, as: UInt64.self)
    destination.storeBytes(of: head, as: UInt64.self)
    destination.storeBytes(of: tail, toByteOffset: count &- 8, as: UInt64.self)
  } else if count >= 4 {
    let head = source.loadUnaligned(as: UInt32.self)
    let tail = source.loadUnaligned(fromByteOffset: count &- 4, as: UInt32.self)
    destination.storeBytes(of: head, as: UInt32.self)
    destination.storeBytes(of: tail, toByteOffset: count &- 4, as: UInt32.self)
  } else if count >= 2 {
    let head = source.loadUnaligned(as: UInt16.self)
    let tail = source.loadUnaligned(fromByteOffset: count &- 2, as: UInt16.self)
    destination.storeBytes(of: head, as: UInt16.self)
    destination.storeBytes(of: tail, toByteOffset: count &- 2, as: UInt16.self)
  } else if count == 1 {
    destination.storeBytes(of: source.load(as: UInt8.self), as: UInt8.self)
  }
}

/// String storage a parser appends raw UTF-8 to, decoding once when it is read.
///
/// This is what a `String` member of a `@StreamParseable` type is stored as in its `Partial`.
/// Appending a chunk copies bytes and never builds a `String`, and a snapshot shares every block the
/// parser has finished with, so reading the value after every chunk stays cheap. Convert with
/// `String(_:)` to read the text.
///
/// **Comparison follows `String`.** `==`, `<` and `hash(into:)`, and `==` against a `String` or
/// any `StringProtocol`, use canonical equivalence, so two spellings of one character are equal.
/// Most comparisons never decode: the bytes are compared first, and both sides are decoded and
/// compared as `String`s only when a non-ASCII byte follows the first byte where they differ.
/// Different lengths alone do not make two values unequal. `==` settles most unequal pairs from
/// their last bytes, such as a value against its snapshot from before an append, and otherwise
/// reads both values up to their first difference.
///
/// **Searching is by UTF-8 bytes**, and the names say so: ``hasUTF8Prefix(_:)``,
/// ``hasUTF8Suffix(_:)``, ``containsUTF8(_:)``, ``utf8Range(of:from:)`` and ``isUTF8Prefix(of:)``
/// compare bytes, which for decoded JSON text is scalar by scalar, and never normalize:
///
/// ```swift
/// StreamString("\u{E9}") == StreamString("e\u{301}")      // true, as for `String`
/// StreamString("e\u{301}").hasUTF8Prefix("\u{E9}")         // false: the bytes differ
/// StreamString("e\u{301}").containsUTF8("e")               // true: scalar, not grapheme, aligned
/// ```
///
/// Convert to `String` first to search by canonical equivalence.
public struct StreamString {
  @usableFromInline
  struct InlineBuffer: Sendable {
    @usableFromInline var word0: UInt64 = 0
    @usableFromInline var word1: UInt64 = 0
    @usableFromInline var word2: UInt64 = 0
    @usableFromInline var word3: UInt64 = 0
    @usableFromInline var word4: UInt64 = 0
    @usableFromInline var word5: UInt64 = 0
    @usableFromInline var word6: UInt64 = 0
    @usableFromInline var word7: UInt64 = 0

    @usableFromInline
    init() {}
  }

  @usableFromInline var inlineBytes = InlineBuffer()
  // Packed layout: bits 0..7 inline count, 8..15 first block shift, 16..23 cached tail shift
  // (reading `blocks.count` on append cost up to -17% byte-fed).
  @usableFromInline var storageBits =
    (StreamString.blockShift &<< 16) | (StreamString.blockShift &<< 8)

  // Nil while inline; once promoted, the filling tail whose header holds all sealed blocks (one
  // retain per copy regardless of length). See PROGRESSION.md, "`StreamString` holds one
  // reference".
  @usableFromInline var tail: StreamStringChunk? = nil

  @usableFromInline static var inlineCapacity: Int { 64 }

  // 512 bytes: the unhinted first block and the canonical logical window. The 8 KiB cap below
  // bounds the tail a snapshot can force an append to copy.
  @usableFromInline static var blockShift: Int { 9 }
  @usableFromInline static var blockCapacity: Int { 1 &<< Self.blockShift }
  @usableFromInline static var blockMask: Int { Self.blockCapacity &- 1 }

  @usableFromInline static var maximumBlockShift: Int { 13 }

  @usableFromInline
  var inlineCount: Int {
    get { self.storageBits & 0xFF }
    set { self.storageBits = (self.storageBits & ~0xFF) | newValue }
  }

  @usableFromInline var startBlockShift: Int { (self.storageBits &>> 8) & 0xFF }
  @usableFromInline var startBlockCapacity: Int { 1 &<< self.startBlockShift }

  @usableFromInline
  var tailBlockCapacity: Int { 1 &<< ((self.storageBits &>> 16) & 0xFF) }

  // Only called while the bytes are inline, which keeps the schedule and the cached tail shift
  // consistent with no sealed blocks.
  @inlinable
  mutating func setStartBlockShift(_ shift: Int) {
    self.storageBits = (shift &<< 16) | (shift &<< 8) | self.inlineCount
  }

  // While the schedule doubles, prefix sums are the geometric series `2^(s+k) - 2^s`; past the cap
  // they grow linearly at `2^13` per block.
  @inlinable
  func sealedPrefix(before block: Int) -> Int {
    let shift = self.startBlockShift
    let ramp = min(block, Self.maximumBlockShift &- shift)
    return (1 &<< (shift &+ ramp)) &- (1 &<< shift)
      &+ ((block &- ramp) &<< Self.maximumBlockShift)
  }

  // Inverts `sealedPrefix`: inside the doubling ramp the block is `log2((position >> s) + 1)`.
  @inlinable
  func sealedPosition(of position: Int) -> (block: Int, offset: Int) {
    let shift = self.startBlockShift
    let rampBytes = (1 &<< Self.maximumBlockShift) &- (1 &<< shift)
    if position < rampBytes {
      let block = Int.bitWidth &- 1 &- ((position &>> shift) &+ 1).leadingZeroBitCount
      return (block, position &- ((1 &<< (shift &+ block)) &- (1 &<< shift)))
    }
    let beyond = position &- rampBytes
    return (
      (Self.maximumBlockShift &- shift) &+ (beyond &>> Self.maximumBlockShift),
      beyond & ((1 &<< Self.maximumBlockShift) &- 1)
    )
  }

  // Empty body relies on property defaults; assigning here caused an outlined stack copy and `nil`
  // retain/release per open (PROGRESSION.md, "The initialiser trap").
  public init() {}

  public init(_ string: some StringProtocol) {
    self.init()
    var copy = String(string)
    copy.withUTF8 { self.append(utf8: $0) }
  }

  // `@inlinable` because `append(utf8:)` and `utf8Count` are: out of line, a client specialisation
  // copied the whole value to the stack per append. One-way: a value that has left inline storage
  // keeps a tail, empty or not.
  @inlinable var usesInlineStorage: Bool { self.tail == nil }

  // The rest are for a promoted value only.
  @inlinable var tailChunk: StreamStringChunk { self.tail.unsafelyUnwrapped }
  @inlinable var sealedBlockCount: Int { self.tailChunk.headerPointer.pointee.blocks.count }
  @inlinable var sealedCount: Int { self.sealedPrefix(before: self.sealedBlockCount) }

  @inlinable
  func sealedBlock(_ index: Int) -> StreamStringChunk {
    self.tailChunk.headerPointer.pointee.blocks[index]
  }

  /// The number of UTF-8 bytes accumulated so far.
  @inlinable
  public var utf8Count: Int {
    self.usesInlineStorage ? self.inlineCount : self.sealedCount &+ self.tailChunk.count
  }

  /// Whether no bytes have accumulated.
  @inlinable
  public var isEmpty: Bool { self.utf8Count == 0 }

  // MARK: Append

  @inlinable
  mutating func append(utf8 buffer: UnsafeBufferPointer<UInt8>) {
    guard let base = buffer.baseAddress, !buffer.isEmpty else { return }
    if self.usesInlineStorage {
      let needed = self.inlineCount &+ buffer.count
      if needed <= Self.inlineCapacity {
        let inlineCount = self.inlineCount
        withUnsafeMutableBytes(of: &self.inlineBytes) { destination in
          destination.baseAddress!.advanced(by: inlineCount).copyMemory(
            from: base, byteCount: buffer.count
          )
        }
        self.inlineCount = needed
        return
      }
      self.promoteSizedInlineStorage(reserving: needed)
    }
    self.appendBlocked(buffer)
  }

  // Sizes the schedule from the full span count (LLM bulk +73.7%, never lowering a reserved shift);
  // `@inline(never)` protects parse-loop inlining. See PROGRESSION.md, "`StreamString`: the first
  // overflow append sizes the schedule from the whole byte count".
  @inlinable
  @inline(never)
  mutating func promoteSizedInlineStorage(reserving needed: Int) {
    let desiredShift = Int.bitWidth &- (needed &- 1).leadingZeroBitCount
    if desiredShift > self.startBlockShift {
      self.setStartBlockShift(min(desiredShift, Self.maximumBlockShift))
    }
    self.promoteInlineStorage(reserving: needed)
  }

  // Whole-string fast path using `streamCopyShortBytes` instead of `memmove`; kept separate from
  // `append(utf8:)` where a copy ladder cost typed LLM byte-fed 7-11% (PROGRESSION.md, "Rejected:
  // a copy ladder on the chunk append path").
  @inline(__always)
  mutating func appendWhole(utf8 bytes: Span<UInt8>) {
    bytes.withUnsafeBufferPointer { buffer in
      guard let base = buffer.baseAddress, !buffer.isEmpty else { return }
      guard self.usesInlineStorage else { return self.appendBlocked(buffer) }
      let inlineCount = self.inlineCount
      let needed = inlineCount &+ buffer.count
      guard needed <= Self.inlineCapacity else { return self.promoteWholeInlineStorage(buffer) }
      withUnsafeMutableBytes(of: &self.inlineBytes) { destination in
        streamCopyShortBytes(
          destination.baseAddress.unsafelyUnwrapped + inlineCount, UnsafeRawPointer(base),
          count: buffer.count
        )
      }
      self.inlineCount = needed
    }
  }

  // Fast-paths an empty value whose whole string fits the first block, skipping `appendBlocked`'s
  // uniqueness check and loop.
  @inline(never)
  mutating func promoteWholeInlineStorage(_ buffer: UnsafeBufferPointer<UInt8>) {
    let count = self.inlineCount
    let needed = count &+ buffer.count
    let desiredShift = Int.bitWidth &- (needed &- 1).leadingZeroBitCount
    if desiredShift > self.startBlockShift {
      self.setStartBlockShift(min(desiredShift, Self.maximumBlockShift))
    }
    if count == 0, needed < self.startBlockCapacity {
      let chunk = StreamStringChunk.make(capacity: needed, blocks: [])
      chunk.bytes.initialize(from: buffer.baseAddress.unsafelyUnwrapped, count: needed)
      chunk.count = needed
      self.tail = chunk
      return
    }
    self.promoteInlineStorage(reserving: needed)
    self.appendBlocked(buffer)
  }

  @inlinable
  mutating func promoteInlineStorage(reserving capacity: Int) {
    let count = self.inlineCount
    let blockCapacity = self.startBlockCapacity
    let reservation = count == 0
      ? min(capacity, blockCapacity)
      : blockCapacity
    let chunk = StreamStringChunk.make(capacity: reservation, blocks: [])
    if count > 0 {
      withUnsafeBytes(of: self.inlineBytes) { source in
        chunk.bytes.initialize(
          from: source.baseAddress!.assumingMemoryBound(to: UInt8.self), count: count
        )
      }
      chunk.count = count
    }
    self.tail = chunk
    self.inlineCount = 0
  }

  @inlinable
  mutating func appendBlocked(_ buffer: UnsafeBufferPointer<UInt8>) {
    guard let base = buffer.baseAddress else { return }
    var blockCapacity = self.tailBlockCapacity
    var offset = 0
    while offset < buffer.count {
      // Ahead of any local reference to the tail, which would itself make it shared.
      let unique = isKnownUniquelyReferenced(&self.tail)
      let count = self.tailChunk.count
      let capacity = self.tailChunk.byteCapacity
      let take = min(blockCapacity &- count, buffer.count &- offset)
      let needed = count &+ take
      if !unique || capacity < needed {
        // Exact-sizes only the first block's empty tail (avoids reallocating every later block);
        // derived from `storageBits` with no extra load.
        let provenLong =
          blockCapacity != self.startBlockCapacity
          || blockCapacity == 1 &<< Self.maximumBlockShift
        let grown = count == 0 && !provenLong ? take : blockCapacity
        self.reallocateTail(capacity: capacity < needed ? grown : capacity, unique: unique)
      }
      let chunk = self.tailChunk
      (chunk.bytes + count).initialize(from: base + offset, count: take)
      chunk.count = needed
      offset &+= take
      guard needed == blockCapacity else { continue }
      if blockCapacity < 1 &<< Self.maximumBlockShift {
        self.storageBits &+= 1 &<< 16
        blockCapacity &<<= 1
      }
      self.sealTail(nextCapacity: blockCapacity)
    }
  }

  @usableFromInline
  @inline(never)
  mutating func reallocateTail(capacity: Int, unique: Bool) {
    let old = self.tailChunk
    let blocks = unique ? old.takeBlocks() : old.headerPointer.pointee.blocks
    let chunk = StreamStringChunk.make(capacity: capacity, blocks: blocks)
    chunk.bytes.initialize(from: old.bytes, count: old.count)
    chunk.count = old.count
    self.tail = chunk
  }

  // The next tail is allocated now because a promoted value always has one; only a value ending
  // exactly on a seal wastes it. The append that filled the old tail made it unique.
  @usableFromInline
  @inline(never)
  mutating func sealTail(nextCapacity: Int) {
    let sealed = self.tailChunk
    var blocks = sealed.takeBlocks()
    // Keyed on `capacity == 0` (not `isEmpty`) so it doesn't override a smaller `streamReserve`
    // hint (+163 mallocs on hinted GSoC).
    if blocks.capacity == 0 { blocks.reserveCapacity(4) }
    blocks.append(sealed)
    self.tail = StreamStringChunk.make(capacity: nextCapacity, blocks: blocks)
  }

  // MARK: Reading

  @inlinable
  func withInlineBuffer<R>(_ body: (UnsafeBufferPointer<UInt8>) throws -> R) rethrows -> R {
    try withUnsafeBytes(of: self.inlineBytes) { source in
      try body(
        UnsafeBufferPointer(
          start: source.baseAddress!.assumingMemoryBound(to: UInt8.self), count: self.inlineCount
        )
      )
    }
  }

  @usableFromInline
  func copyBytes(in range: Range<Int>, to destination: UnsafeMutableBufferPointer<UInt8>) {
    guard let base = destination.baseAddress, !range.isEmpty else { return }
    if self.usesInlineStorage {
      self.withInlineBuffer { source in
        base.initialize(from: source.baseAddress! + range.lowerBound, count: range.count)
      }
      return
    }
    let sealed = self.sealedCount
    var written = 0
    var position = range.lowerBound
    while position < min(range.upperBound, sealed) {
      let (index, start) = self.sealedPosition(of: position)
      let block = self.sealedBlock(index)
      let take = min(block.count &- start, range.upperBound &- position)
      (base + written).initialize(from: block.bytes + start, count: take)
      written &+= take
      position &+= take
    }
    guard position < range.upperBound else { return }
    (base + written).initialize(
      from: self.tailChunk.bytes + (position &- sealed),
      count: range.upperBound &- position
    )
  }

  @usableFromInline
  func decode(in range: Range<Int>) -> String {
    guard !range.isEmpty else { return "" }
    if self.usesInlineStorage {
      return self.withInlineBuffer { buffer in
        String(
          decoding: UnsafeBufferPointer(rebasing: buffer[range.lowerBound..<range.upperBound]),
          as: UTF8.self
        )
      }
    }
    let sealed = self.sealedCount
    if range.lowerBound >= sealed {
      let tail = self.tailChunk
      precondition(range.upperBound &- sealed <= tail.count, "StreamString byte range out of range")
      return String(
        decoding: UnsafeBufferPointer(
          start: tail.bytes + (range.lowerBound &- sealed), count: range.count
        ),
        as: UTF8.self
      )
    }
    let (firstBlock, start) = self.sealedPosition(of: range.lowerBound)
    let block = self.sealedBlock(firstBlock)
    if range.count <= block.count &- start {
      return String(
        decoding: UnsafeBufferPointer(start: block.bytes + start, count: range.count),
        as: UTF8.self
      )
    }
    let buffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: range.count)
    defer { buffer.deallocate() }
    self.copyBytes(in: range, to: buffer)
    return String(decoding: buffer, as: UTF8.self)
  }
}

// MARK: - Byte access

extension StreamString {
  @inlinable
  func utf8Byte(at position: Int) -> UInt8 {
    if self.usesInlineStorage {
      // Both bounds: past this arm `UnsafeBufferPointer.subscript` checks only in debug.
      precondition(
        position >= 0 && position < self.inlineCount, "StreamString byte offset out of range"
      )
      return self.withInlineBuffer { $0[position] }
    }
    let sealed = self.sealedCount
    if position < sealed {
      // A negative position lands on a block index past the array's bounds, which traps.
      let (block, offset) = self.sealedPosition(of: position)
      return self.sealedBlock(block).bytes[offset]
    }
    let offset = position &- sealed
    precondition(offset < self.tailChunk.count, "StreamString byte offset out of range")
    return self.tailChunk.bytes[offset]
  }

  // `[position, position + count)` must not cross a 512-byte window: seals and the tail are
  // 512-aligned after promotion, and an inline value is one window.
  @usableFromInline
  func withWindow<R>(
    at position: Int, count: Int, _ body: (UnsafeBufferPointer<UInt8>) -> R
  ) -> R {
    // Unchecked in release: callers derive `count` from the 512 mask, safe only because
    // `startBlockShift >= 9` (`init`, and `setStartBlockShift`'s callers only raise it).
    assert(
      count >= 0 && position >= 0 && position &+ count <= self.utf8Count,
      "StreamString window out of range"
    )
    assert(
      self.usesInlineStorage || count <= 512 &- (position & 511),
      "StreamString window crosses a physical block boundary"
    )
    if self.usesInlineStorage {
      return self.withInlineBuffer { buffer in
        body(UnsafeBufferPointer(start: buffer.baseAddress! + position, count: count))
      }
    }
    let sealed = self.sealedCount
    if position < sealed {
      let (block, offset) = self.sealedPosition(of: position)
      return body(UnsafeBufferPointer(start: self.sealedBlock(block).bytes + offset, count: count))
    }
    return body(UnsafeBufferPointer(start: self.tailChunk.bytes + (position &- sealed), count: count))
  }
}

// MARK: - Key words

// Shares `Span<UInt8>._streamPaddedWord(at:)`'s encoding, so a generated `String`-raw enum matcher
// gets the codegen it has for object keys and never materializes a `String`.
extension StreamString {
  // Precondition: `start` is 8-byte aligned (never crosses a 512 B block). Matchers must still
  // check `utf8Count` because decoded NUL equals zero padding.
  @inlinable
  public func _streamPaddedWord(at start: Int) -> UInt64 {
    // Debug only: a `precondition` would land on the generated enum matcher path.
    assert(
      start & 7 == 0, "StreamString._streamPaddedWord(at:) requires an eight-byte aligned start"
    )
    let count = self.utf8Count
    guard start >= 0, start < count else { return 0 }
    // Clamped rather than overread: unlike a key span, a value's last block ends where it does.
    let available = min(8, count &- start)
    return self.withWindow(at: start, count: available) { buffer in
      streamPaddedWord(
        base: UnsafeRawPointer(buffer.baseAddress.unsafelyUnwrapped),
        from: 0,
        to: available
      )
    }
  }

  @inlinable
  public func _streamPaddedLeadingWord() -> UInt64 {
    self._streamPaddedWord(at: 0)
  }
}

// MARK: - Scalar decoding

extension StreamString {
  // Maximal-subpart UTF-8 repair matching `String`; narrowed second-byte ranges reject overlongs
  // and surrogates.
  @usableFromInline
  func decodeScalar(at position: Int) -> (scalar: Unicode.Scalar, length: Int) {
    let lead = self.utf8Byte(at: position)
    if lead < 0x80 { return (Unicode.Scalar(lead), 1) }
    let length: Int
    var second: ClosedRange<UInt8> = 0x80...0xBF
    switch lead {
    case 0xC2...0xDF: length = 2
    case 0xE0: length = 3; second = 0xA0...0xBF
    case 0xE1...0xEC, 0xEE, 0xEF: length = 3
    case 0xED: length = 3; second = 0x80...0x9F
    case 0xF0: length = 4; second = 0x90...0xBF
    case 0xF1...0xF3: length = 4
    case 0xF4: length = 4; second = 0x80...0x8F
    default: return ("\u{FFFD}", 1)
    }
    let count = self.utf8Count
    guard position &+ 1 < count else { return ("\u{FFFD}", 1) }
    let byte1 = self.utf8Byte(at: position &+ 1)
    guard second.contains(byte1) else { return ("\u{FFFD}", 1) }
    // The lead's payload mask follows from its length: 0x1F, 0x0F, 0x07 for two, three, four.
    var value = UInt32(lead & (0x7F &>> UInt8(length)))
    value = value &<< 6 | UInt32(byte1 & 0x3F)
    if length > 2 {
      guard position &+ 2 < count else { return ("\u{FFFD}", 2) }
      let byte2 = self.utf8Byte(at: position &+ 2)
      guard byte2 & 0xC0 == 0x80 else { return ("\u{FFFD}", 2) }
      value = value &<< 6 | UInt32(byte2 & 0x3F)
    }
    if length > 3 {
      guard position &+ 3 < count else { return ("\u{FFFD}", 3) }
      let byte3 = self.utf8Byte(at: position &+ 3)
      guard byte3 & 0xC0 == 0x80 else { return ("\u{FFFD}", 3) }
      value = value &<< 6 | UInt32(byte3 & 0x3F)
    }
    // In range and not a surrogate by the second-byte narrowing above.
    return (Unicode.Scalar(value).unsafelyUnwrapped, length)
  }

  // Backs off over at most three continuation bytes, so a window cut never tears a scalar.
  @usableFromInline
  func scalarAlignedOffset(before limit: Int) -> Int {
    var end = limit
    var steps = 0
    while steps < 3, end > 0, end < self.utf8Count, self.utf8Byte(at: end) & 0xC0 == 0x80 {
      end &-= 1
      steps &+= 1
    }
    return end
  }
}

// MARK: - UTF8View

extension StreamString {
  /// A random access view of the accumulated UTF-8 bytes.
  ///
  /// Byte offsets are the currency for substrings: a renderer that has drawn the first `n` bytes
  /// asks for `string.utf8[n...]` and decodes just the suffix, without materializing what it
  /// already drew.
  public struct UTF8View: RandomAccessCollection {
    public typealias Element = UInt8

    @usableFromInline let base: StreamString

    @usableFromInline
    init(_ base: StreamString) {
      self.base = base
    }

    @inlinable
    public var startIndex: Int { 0 }

    @inlinable
    public var endIndex: Int { self.base.utf8Count }

    @inlinable
    public subscript(position: Int) -> UInt8 {
      self.base.utf8Byte(at: position)
    }
  }

  /// The accumulated bytes as a random access collection.
  @inlinable
  public var utf8: UTF8View {
    UTF8View(self)
  }
}

// MARK: - UnicodeScalarView

extension StreamString {
  /// A bidirectional view of the accumulated bytes as Unicode scalars.
  ///
  /// Indices are byte offsets, the same currency as ``utf8``, so an index moves freely between
  /// the two views. Ill-formed bytes decode as the repairing `String` decode does: one U+FFFD per
  /// byte that cannot begin a sequence, and one per sequence cut short. Table-free, so it stays
  /// inside the embedded subset.
  public struct UnicodeScalarView: BidirectionalCollection {
    public typealias Element = Unicode.Scalar

    @usableFromInline let base: StreamString

    @usableFromInline
    init(_ base: StreamString) {
      self.base = base
    }

    @inlinable
    public var startIndex: Int { 0 }

    @inlinable
    public var endIndex: Int { self.base.utf8Count }

    public func index(after index: Int) -> Int {
      index &+ self.base.decodeScalar(at: index).length
    }

    public func index(before index: Int) -> Int {
      self.base.scalarIndex(before: index)
    }

    public subscript(position: Int) -> Unicode.Scalar {
      self.base.decodeScalar(at: position).scalar
    }
  }

  /// The accumulated bytes as Unicode scalars, indexed by byte offset.
  @inlinable
  public var unicodeScalars: UnicodeScalarView {
    UnicodeScalarView(self)
  }
}

// MARK: - Characters

extension StreamString {
  /// The accumulated text as the same forward sequence of extended grapheme clusters that a
  /// Swift `String` exposes as `Character` elements.
  public struct CharacterSequence: Sequence, IteratorProtocol {
    @usableFromInline var base: StreamString
    @usableFromInline var offset = 0

    @usableFromInline
    init(_ base: StreamString) {
      self.base = base
    }

    public mutating func next() -> Character? {
      guard self.offset < self.base.utf8Count else { return nil }
      let span = self.base.characterSpan(at: self.offset)
      self.offset = span.end
      return span.character
    }
  }

  /// The accumulated text as forward `Character` values, agreeing with iteration over `String`.
  public var characters: CharacterSequence {
    CharacterSequence(self)
  }
}

// MARK: - String bridging

extension String {
  /// Decodes the accumulated bytes, repairing any ill-formed UTF-8.
  public init(_ streamString: StreamString) {
    self = streamString.decode(in: 0..<streamString.utf8Count)
  }

  /// Decodes a byte range of a ``StreamString``, repairing any ill-formed UTF-8.
  ///
  /// A slice's bounds are byte offsets, so a boundary that lands inside a multi-byte character
  /// decodes with replacement characters at the cut. Offsets that came from the view itself —
  /// a previously read `endIndex`, a delta boundary — land between characters and decode clean.
  public init(_ slice: Slice<StreamString.UTF8View>) {
    self = slice.base.base.decode(in: slice.startIndex..<slice.endIndex)
  }
}

// `StreamString` cannot conform to `StringProtocol`: it requires `String.Index` positions and
// `Character` elements, and the stdlib admits only `String` and `Substring`. This bridges instead.
extension Substring {
  /// Decodes the accumulated bytes into a `Substring`, repairing any ill-formed UTF-8.
  public init(_ streamString: StreamString) {
    self = String(streamString)[...]
  }

  /// Decodes a byte range of a ``StreamString`` into a `Substring`, repairing any ill-formed
  /// UTF-8.
  public init(_ slice: Slice<StreamString.UTF8View>) {
    self = String(slice)[...]
  }
}

// MARK: - Conformances

extension StreamString: ExpressibleByStringInterpolation {
  public init(stringLiteral value: String) {
    self.init(value)
  }

  // Custom, so segments append as bytes instead of assembling a `String` first.
  public struct StringInterpolation: StringInterpolationProtocol {
    @usableFromInline var value: StreamString

    public init(literalCapacity: Int, interpolationCount: Int) {
      self.value = StreamString()
      self.value.streamReserve(utf8ByteCount: literalCapacity)
    }

    public mutating func appendLiteral(_ literal: String) {
      self.value.append(literal)
    }

    public mutating func appendInterpolation(_ other: StreamString) {
      self.value.append(other)
    }

    public mutating func appendInterpolation(_ text: some StringProtocol) {
      self.value.append(text)
    }

    public mutating func appendInterpolation(_ item: some TextOutputStreamable) {
      item.write(to: &self.value)
    }

    #if !hasFeature(Embedded)
      public mutating func appendInterpolation<T>(_ item: T) {
        self.value.append(String(describing: item))
      }
    #endif
  }

  public init(stringInterpolation: StringInterpolation) {
    self = stringInterpolation.value
  }
}

// Canonical equivalence, as `String` compares: see `StreamString+Reading.swift`.
extension StreamString: Equatable {
  public static func == (lhs: Self, rhs: Self) -> Bool {
    // Equal lengths first: a deduplicated stream mostly compares a value with its own snapshot.
    var common: Int?
    if lhs.utf8Count == rhs.utf8Count {
      let agreed = lhs.utf8CommonPrefixCount(rhs)
      if agreed == lhs.utf8Count { return true }
      common = agreed
    }
    if streamLastBytesDiffer(lhs.utf8LastByte, rhs.utf8LastByte) { return false }
    if let ordering = lhs.utf8Ordering(rhs, common: common) { return ordering == 0 }
    return String(lhs) == String(rhs)
  }

  // `nil` when the bytes do not decide the order and only decoding can. `common` is the common
  // prefix's length when the caller already has it.
  @usableFromInline
  func utf8Ordering(_ other: Self, common known: Int? = nil) -> Int? {
    let common = known ?? self.utf8CommonPrefixCount(other)
    guard self.utf8IsASCII(from: common), other.utf8IsASCII(from: common) else { return nil }
    return streamASCIITailOrdering(
      common < self.utf8Count ? self.utf8Byte(at: common) : nil,
      common < other.utf8Count ? other.utf8Byte(at: common) : nil
    )
  }

  @inline(__always)
  func utf8CommonPrefixCount(_ other: Self) -> Int {
    let count = min(self.utf8Count, other.utf8Count)
    var position = 0
    while position < count {
      let take = min(Self.blockCapacity &- (position & Self.blockMask), count &- position)
      let agreed = self.withWindow(at: position, count: take) { left in
        other.withWindow(at: position, count: take) { right in
          streamFirstDifference(left.baseAddress!, right.baseAddress!, count: take)
        }
      }
      position &+= agreed
      guard agreed == take else { break }
    }
    return position
  }

  @usableFromInline
  func utf8CommonPrefixCount(_ buffer: UnsafeBufferPointer<UInt8>) -> Int {
    let count = min(self.utf8Count, buffer.count)
    var position = 0
    while position < count {
      let take = min(Self.blockCapacity &- (position & Self.blockMask), count &- position)
      let agreed = self.withWindow(at: position, count: take) { source in
        streamFirstDifference(source.baseAddress!, buffer.baseAddress! + position, count: take)
      }
      position &+= agreed
      guard agreed == take else { break }
    }
    return position
  }

  @usableFromInline
  func utf8IsASCII(from offset: Int) -> Bool {
    let count = self.utf8Count
    var position = offset
    while position < count {
      let take = min(Self.blockCapacity &- (position & Self.blockMask), count &- position)
      let isASCII = self.withWindow(at: position, count: take) { window in
        streamBytesAreASCII(window.baseAddress!, count: take)
      }
      guard isASCII else { return false }
      position &+= take
    }
    return true
  }
}

// Against `String` directly: `partial.title == expected` is the commonest client comparison.
extension StreamString {
  @usableFromInline
  func utf8Matches(_ buffer: UnsafeBufferPointer<UInt8>, at offset: Int) -> Bool {
    guard offset >= 0, offset &+ buffer.count <= self.utf8Count else { return false }
    guard let base = buffer.baseAddress, !buffer.isEmpty else { return true }
    let end = offset &+ buffer.count
    var compared = 0
    var position = offset
    while position < end {
      let take = min(Self.blockCapacity &- (position & Self.blockMask), end &- position)
      let matches = self.withWindow(at: position, count: take) { source in
        streamBytesEqual(source.baseAddress!, UnsafeRawPointer(base + compared), count: take)
      }
      guard matches else { return false }
      compared &+= take
      position &+= take
    }
    return true
  }

  @inlinable
  public static func == (lhs: Self, rhs: some StringProtocol) -> Bool {
    lhs.textEquals(rhs)
  }

  @inlinable
  public static func == (lhs: some StringProtocol, rhs: Self) -> Bool {
    rhs.textEquals(lhs)
  }

  @inlinable
  public static func != (lhs: Self, rhs: some StringProtocol) -> Bool {
    !lhs.textEquals(rhs)
  }

  @inlinable
  public static func != (lhs: some StringProtocol, rhs: Self) -> Bool {
    !rhs.textEquals(lhs)
  }

}

// Spelled out because optional lifting only reaches the homogeneous operator. Free functions: a
// member operator must take `StreamString` itself somewhere.

@inlinable
public func == (lhs: StreamString?, rhs: some StringProtocol) -> Bool {
  lhs?.textEquals(rhs) ?? false
}

@inlinable
public func == (lhs: some StringProtocol, rhs: StreamString?) -> Bool {
  rhs?.textEquals(lhs) ?? false
}

@inlinable
public func != (lhs: StreamString?, rhs: some StringProtocol) -> Bool {
  !(lhs?.textEquals(rhs) ?? false)
}

@inlinable
public func != (lhs: some StringProtocol, rhs: StreamString?) -> Bool {
  !(rhs?.textEquals(lhs) ?? false)
}

// MARK: - Searching

extension StreamString {
  /// Whether the accumulated bytes start with `prefix`'s UTF-8, compared byte-wise.
  public func hasUTF8Prefix(_ prefix: some StringProtocol) -> Bool {
    self.utf8HasPrefix(prefix)
  }

  /// Whether the accumulated bytes are a prefix of `text`'s UTF-8, compared byte-wise —
  /// including when they are all of it.
  ///
  /// The direction a *streaming* match needs: whether what has arrived so far is still consistent
  /// with `text`.
  public func isUTF8Prefix(of text: some StringProtocol) -> Bool {
    var copy = String(text)
    return copy.withUTF8 { buffer in
      let count = self.utf8Count
      guard count <= buffer.count else { return false }
      return self.utf8Matches(UnsafeBufferPointer(start: buffer.baseAddress, count: count), at: 0)
    }
  }

  /// Whether the accumulated bytes end with `suffix`'s UTF-8, compared byte-wise.
  public func hasUTF8Suffix(_ suffix: some StringProtocol) -> Bool {
    self.utf8HasSuffix(suffix)
  }

  /// The byte range of the first occurrence of `needle`'s UTF-8 at or after `offset`, compared
  /// byte-wise.
  ///
  /// The bounds are byte offsets. A match in well-formed text is scalar-aligned but not
  /// necessarily grapheme-aligned: `"e"` matches inside a decomposed `"é"`. An empty needle matches
  /// emptily at `offset`. The worst case is quadratic.
  public func utf8Range(of needle: some StringProtocol, from offset: Int = 0) -> Range<Int>? {
    precondition(
      offset >= 0 && offset <= self.utf8Count, "StreamString byte offset out of range"
    )
    return self.utf8Search(for: needle, from: offset)
  }

  /// Whether `other`'s UTF-8 occurs anywhere in the accumulated bytes, compared byte-wise.
  public func containsUTF8(_ other: some StringProtocol) -> Bool {
    self.utf8Range(of: other) != nil
  }
}

// MARK: - Appending

extension StreamString {
  /// Reserves room for `utf8ByteCount` UTF-8 bytes, promoting out of the inline representation
  /// when the request cannot fit there.
  ///
  /// A request that is not larger than the current count, negative ones included, does nothing.
  @inlinable
  public mutating func streamReserve(utf8ByteCount: Int) {
    guard utf8ByteCount > self.utf8Count else { return }
    if self.usesInlineStorage {
      guard utf8ByteCount > Self.inlineCapacity else { return }
      let half = (utf8ByteCount &>> 1) &+ (utf8ByteCount & 1)
      let desiredShift = Int.bitWidth &- (half &- 1).leadingZeroBitCount
      let blockShift = min(max(desiredShift, Self.blockShift), Self.maximumBlockShift)
      // Only ever raises: an append-sized promotion cannot have run yet (no blocked bytes), and
      // a lower late hint must not shrink the schedule the cached tail shift already follows.
      if blockShift > self.startBlockShift {
        self.setStartBlockShift(blockShift)
      }
      self.promoteInlineStorage(reserving: utf8ByteCount)
    }
    // As `ContiguousArray.reserveCapacity`: a shared tail is copied even when it is large enough.
    let unique = isKnownUniquelyReferenced(&self.tail)
    let wanted = min(utf8ByteCount, self.tailBlockCapacity)
    let capacity = self.tailChunk.byteCapacity
    if !unique || capacity < wanted {
      self.reallocateTail(capacity: max(capacity, wanted), unique: unique)
    }
    self.tailChunk.headerPointer.pointee.blocks.reserveCapacity(
      self.sealedPosition(of: utf8ByteCount &- 1).block &+ 1
    )
  }

  /// Appends the UTF-8 bytes of `text`.
  public mutating func append(_ text: some StringProtocol) {
    var copy = String(text)
    copy.withUTF8 { buffer in
      self.append(utf8: buffer)
    }
  }

  /// Appends another accumulation, one contiguous storage window at a time, without materializing
  /// either side.
  public mutating func append(_ other: StreamString) {
    if other.usesInlineStorage {
      other.withInlineBuffer { self.append(utf8: $0) }
      return
    }
    // `other` holds its chunks for the whole loop, so `x.append(x)` reads storage the appends to
    // `self` only ever copy away from.
    let tail = other.tailChunk
    for block in tail.headerPointer.pointee.blocks {
      self.append(utf8: block.buffer)
    }
    self.append(utf8: tail.buffer)
  }

  /// Appends a single character's UTF-8 bytes.
  public mutating func append(_ character: Character) {
    self.append(String(character))
  }

  public static func += (lhs: inout Self, rhs: Self) {
    lhs.append(rhs)
  }

  public static func += (lhs: inout Self, rhs: some StringProtocol) {
    lhs.append(rhs)
  }

  public static func + (lhs: Self, rhs: Self) -> Self {
    var value = lhs
    value.append(rhs)
    return value
  }
}

extension StreamString: TextOutputStream {
  public mutating func write(_ string: String) {
    self.append(string)
  }
}

extension StreamString: TextOutputStreamable {
  // Block at a time, so the whole value is never materialized.
  public func write<Target: TextOutputStream>(to target: inout Target) {
    var position = 0
    while position < self.utf8Count {
      var end = self.scalarAlignedOffset(
        before: min(position &+ Self.blockCapacity, self.utf8Count)
      )
      if end <= position { end = min(position &+ 4, self.utf8Count) }
      target.write(self.decode(in: position..<end))
      position = end
    }
  }
}

// Hashes normalized text so ASCII in-place hashing agrees with NFC (e.g. `"K"` and `"\u{212A}"`).
// Both paths terminate with `0xFF` (invalid in UTF-8) to match across chunk splits.
extension StreamString: Hashable {
  public func hash(into hasher: inout Hasher) {
    if self.utf8IsASCII(from: 0) {
      var position = 0
      while position < self.utf8Count {
        let take = min(Self.blockCapacity, self.utf8Count &- position)
        self.withWindow(at: position, count: take) {
          hasher.combine(bytes: UnsafeRawBufferPointer($0))
        }
        position &+= take
      }
    } else {
      String(self)._withNFCCodeUnits { hasher.combine($0) }
    }
    hasher.combine(0xFF as UInt8)
  }
}

// By normalized scalars, as `String` orders: see `StreamString+Reading.swift`.
extension StreamString: Comparable {
  public static func < (lhs: Self, rhs: Self) -> Bool {
    if let ordering = lhs.utf8Ordering(rhs) { return ordering < 0 }
    return String(lhs) < String(rhs)
  }
}

// `@unchecked` because `ManagedBuffer` isn't `Sendable`; chunks are written only when uniquely
// owned.
extension StreamString: @unchecked Sendable {}

extension StreamString: CustomStringConvertible {
  public var description: String {
    String(self)
  }
}

extension StreamString: CustomDebugStringConvertible {
  public var debugDescription: String {
    String(self).debugDescription
  }
}

#if !hasFeature(Embedded)
  // Otherwise a reflecting printer dumps the blocks and the tail.
  extension StreamString: CustomReflectable {
    public var customMirror: Mirror {
      Mirror(reflecting: String(self))
    }
  }

  extension StreamString: Encodable {
    public func encode(to encoder: any Encoder) throws {
      var container = encoder.singleValueContainer()
      try container.encode(String(self))
    }
  }

  extension StreamString: Decodable {
    public init(from decoder: any Decoder) throws {
      let container = try decoder.singleValueContainer()
      self.init(try container.decode(String.self))
    }
  }
#endif

// MARK: - Parsing conformances

extension StreamString: StreamInitializable {
  public static func streamInitialValue() -> Self { Self() }
}

extension StreamString: StreamStringConvertible {
  @discardableResult
  @inlinable
  public mutating func streamAppend(utf8 bytes: Span<UInt8>, info: StringInfo) -> StreamApplyResult {
    bytes.withUnsafeBufferPointer { buffer in
      self.append(utf8: buffer)
    }
    // Storage grows to fit; the constant folds away once the schema closure specializes.
    return .applied
  }
}

extension StreamString: StreamPartial {}

extension StreamString: StreamParseable {
  public typealias Partial = Self
}
