// `StreamString`'s read surface above its byte primitives. The public methods forward here.

// MARK: - Scalar traversal

extension StreamString {
  // When the lead byte reached does not span back to `index`, the byte before `index` stands alone
  // as U+FFFD, so backward and forward traversal visit the same positions.
  @usableFromInline
  func scalarIndex(before index: Int) -> Int {
    var candidate = index &- 1
    var steps = 0
    while steps < 3, candidate > 0, self.utf8Byte(at: candidate) & 0xC0 == 0x80 {
      candidate &-= 1
      steps &+= 1
    }
    return candidate &+ self.decodeScalar(at: candidate).length >= index ? candidate : index &- 1
  }
}

// MARK: - Characters

// Forward `Character` access. Grapheme segmentation is not public API, so boundaries come from
// `String`'s own breaker over a small decoded window, grown while its first character fills it.
extension StreamString {
  @usableFromInline
  func characterSpan(at offset: Int) -> (character: Character, end: Int) {
    var windowEnd = self.scalarAlignedOffset(before: min(offset &+ 8, self.utf8Count))
    if windowEnd <= offset { windowEnd = min(offset &+ 4, self.utf8Count) }
    while true {
      let window = self.decode(in: offset..<windowEnd)
      let first = window.first ?? "\u{FFFD}"
      var end = offset &+ first.utf8.count
      // A decode that did not round-trip its byte count repaired something, so the character's
      // decoded length is not its byte length: walk its scalars back through the same repair. All
      // of them, or a multi-scalar character's tail is read again as the next character.
      if window.utf8.count != windowEnd &- offset {
        end = offset
        for _ in first.unicodeScalars { end &+= self.decodeScalar(at: end).length }
      }
      if end < windowEnd || windowEnd == self.utf8Count { return (first, end) }
      let grown = self.scalarAlignedOffset(
        before: min(offset &+ (windowEnd &- offset) &* 2, self.utf8Count)
      )
      guard grown > windowEnd else { return (first, end) }
      windowEnd = grown
    }
  }
}

// MARK: - Comparison as `String` compares

// `==`, `<` and hashing follow `String`: canonical equivalence, ordered by normalized scalars. Most
// comparisons never decode. Two texts whose bytes agree up to some offset and are ASCII from there
// on normalize to the shared prefix's normalization followed by their own ASCII tails: no ASCII
// byte composes with what precedes it, and one ends any sequence the prefix left open, which then
// repairs alike on both sides. So the byte order at that offset is `String`'s order. Any other pair
// is decoded.

// For two texts whose bytes agree up to an offset and are ASCII from there. Each argument is one
// text's byte at that offset, `nil` where it has ended; the result is negative, zero or positive.
func streamASCIITailOrdering(_ left: UInt8?, _ right: UInt8?) -> Int {
  switch (left, right) {
  case (nil, nil): 0
  case (nil, _): -1
  case (_, nil): 1
  case let (left?, right?): left < right ? -1 : 1
  }
}

// Whether the last bytes alone, `nil` for an empty text, prove two texts unequal.
//
// An ASCII last byte is the last scalar of the normalized text as well: nothing composes with it or
// reorders past it, and it ends any sequence left open before it. No text normalizes to nothing, so
// an empty text differs from any other. This keeps a deduplicated stream's comparison, a value
// against its own snapshot from one append earlier, O(1).
func streamLastBytesDiffer(_ left: UInt8?, _ right: UInt8?) -> Bool {
  switch (left, right) {
  case (nil, nil): false
  case (nil, _), (_, nil): true
  case let (left?, right?): left != right && (left | right) < 0x80
  }
}

extension StreamString {
  @usableFromInline
  var utf8LastByte: UInt8? {
    let count = self.utf8Count
    return count > 0 ? self.utf8Byte(at: count &- 1) : nil
  }

  // `nil` when a non-ASCII byte follows the first difference, so only decoding can decide.
  @usableFromInline
  func utf8Ordering(_ buffer: UnsafeBufferPointer<UInt8>) -> Int? {
    let common = self.utf8CommonPrefixCount(buffer)
    guard self.utf8IsASCII(from: common), streamBytesAreASCII(buffer, from: common) else {
      return nil
    }
    return streamASCIITailOrdering(
      common < self.utf8Count ? self.utf8Byte(at: common) : nil,
      common < buffer.count ? buffer[common] : nil
    )
  }

  @usableFromInline
  func textEquals(_ other: some StringProtocol) -> Bool {
    var copy = String(other)
    let decided: Bool? = copy.withUTF8 { buffer in
      if streamLastBytesDiffer(self.utf8LastByte, buffer.last) { return false }
      return self.utf8Ordering(buffer).map { $0 == 0 }
    }
    if let decided { return decided }
    return self.decode(in: 0..<self.utf8Count) == copy
  }
}

// MARK: - Searching

extension StreamString {
  @usableFromInline
  func utf8HasPrefix(_ prefix: some StringProtocol) -> Bool {
    var copy = String(prefix)
    return copy.withUTF8 { self.utf8Matches($0, at: 0) }
  }

  @usableFromInline
  func utf8HasSuffix(_ suffix: some StringProtocol) -> Bool {
    var copy = String(suffix)
    return copy.withUTF8 { buffer in
      self.utf8Matches(buffer, at: self.utf8Count &- buffer.count)
    }
  }

  // Quadratic in the worst case. `offset` is unchecked: the caller's `precondition` covers it.
  @usableFromInline
  func utf8Search(for needle: some StringProtocol, from offset: Int) -> Range<Int>? {
    var copy = String(needle)
    return copy.withUTF8 { buffer in
      guard !buffer.isEmpty else { return offset..<offset }
      guard buffer.count <= self.utf8Count &- offset else { return nil }
      let first = buffer[0]
      let last = self.utf8Count &- buffer.count
      var position = offset
      while position <= last {
        if self.utf8Byte(at: position) == first, self.utf8Matches(buffer, at: position) {
          return position..<(position &+ buffer.count)
        }
        position &+= 1
      }
      return nil
    }
  }
}
