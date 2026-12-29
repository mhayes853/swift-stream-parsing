// Short indices and accumulators keep the scanner kernels close to their measured operations.
// swiftlint:disable identifier_name
import StreamParsingShims

// MARK: - Whitespace and string runs

// SIMD16 beat scalar, SWAR and SIMD32 at every run length on arm64 (table in PROGRESSION.md):
// NEON registers are 128 bits, so SIMD32 lowers to two operations plus a recombine.

@inlinable package var streamScannerVectorWidth: Int { 16 }

// `containsNonASCII` comes from bytes the scan has already loaded, so string values skip a second
// ASCII pass. It is exact: bytes after the terminating lane are masked out.
@usableFromInline
package struct StreamStringRun: Hashable, Sendable {
  @usableFromInline package let end: Int
  @usableFromInline package let containsNonASCII: Bool

  @usableFromInline
  package init(end: Int, containsNonASCII: Bool) {
    self.end = end
    self.containsNonASCII = containsNonASCII
  }
}

// JSON whitespace as a 64-bit set indexed by the byte: tab, line feed, carriage return and space.
// The smart shift is deliberate: it yields zero past 63, where a masking shift would alias byte 64
// onto byte 0.
@inlinable
package var streamWhitespaceBitmap: UInt64 { 0x0000_0001_0000_2600 }

@inlinable
@inline(__always)
package func streamIsWhitespace(_ byte: UInt8) -> Bool {
  (streamWhitespaceBitmap >> UInt64(byte)) & 1 != 0
}

// The lowest set lane, or 16 when there is none. Mask bytes are 0xFF or 0x00, so a word's trailing
// zero count over eight is its lane, and two empty words give 8 + 8. Combined arithmetically
// because LLVM's x86 `cmov` converter turns a ternary here back into a branch.
@inlinable
@inline(__always)
package func streamFirstHitLane(_ mask: SIMDMask<SIMD16<Int8>>) -> Int {
  let words = unsafeBitCast(streamMaskBytes(mask), to: SIMD2<UInt64>.self)
  let lowCount = UInt64(littleEndian: words[0]).trailingZeroBitCount
  let highCount = UInt64(littleEndian: words[1]).trailingZeroBitCount
  let lowEmpty = 0 &- (lowCount &>> 6)
  return (lowCount &>> 3) &+ ((highCount &>> 3) & lowEmpty)
}

#if arch(arm64)
  // A shim because `vshrn_n_u16`'s immediate shift cannot be imported. Each mask byte becomes a
  // nibble, hence the division by four; a zero mask counts 64 and answers 16.
  @inlinable
  @inline(__always)
  package func streamFirstHitLaneNEON(_ mask: SIMDMask<SIMD16<Int8>>) -> Int {
    stream_parsing_movemask_u8(streamMaskBytes(mask)).trailingZeroBitCount &>> 2
  }
#endif

@inlinable
@inline(__always)
package func streamVectorContainsNonASCII(_ bytes: SIMD16<UInt8>) -> Bool {
  #if arch(arm64)
    return stream_parsing_any_high_u8(bytes) != 0
  #elseif arch(x86_64)
    return stream_parsing_movemask_x86(bytes) != 0
  #else
    // Two words rather than `any(mask)`, some forms of which call `SIMD.min` out of line.
    let words = unsafeBitCast(bytes, to: SIMD2<UInt64>.self)
    return (words[0] | words[1]) & 0x8080_8080_8080_8080 != 0
  #endif
}

@inlinable
@inline(__always)
package func streamStringRun(base: UnsafeRawPointer, from: Int, to: Int) -> StreamStringRun {
  if from < to {
    let first = base.load(fromByteOffset: from, as: UInt8.self)
    if first == .asciiQuote || first == .asciiBackslash || first < .asciiSpace {
      return StreamStringRun(end: from, containsNonASCII: false)
    }
  }

#if arch(arm64)
  let two = SIMD16<UInt8>(repeating: 2)
  let backslash = SIMD16<UInt8>(repeating: .asciiBackslash)
  let space = SIMD16<UInt8>(repeating: .asciiSpace)
#else
  let quote = SIMD16<UInt8>(repeating: .asciiQuote)
  let backslash = SIMD16<UInt8>(repeating: .asciiBackslash)
  let space = SIMD16<UInt8>(repeating: .asciiSpace)
#if !arch(x86_64)
  let lanes = SIMD16<UInt8>(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15)
#endif
#endif

  var scanned = SIMD16<UInt8>.zero
  var i = from
  // The AVX2 escalation bound, folded into the loop bound because a per-iteration counter cost Qwen
  // -5.0%. Do not read `streamHasAVX2` here: its lazy-init accessor in this inlined body cost CITM
  // -9.9%. See PROGRESSION.md, "The x86 escalation bound in `streamStringRun`".
#if arch(x86_64)
  let narrowLimit = Swift.min(to, from &+ 2 &* streamScannerVectorWidth)
#else
  let narrowLimit = to
#endif
  while i &+ streamScannerVectorWidth <= narrowLimit {
    let chunk = base.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
#if arch(arm64)
    // `(chunk ^ 2) <= 0x20` matches `0x00...0x1F` and `"` (0x22) in two ops instead of three, and
    // one `shrn` movemask answers both "any hit" and "which lane" in a single V->GP transfer.
    let hit = (chunk ^ two) .<= space .| chunk .== backslash
    let mask = stream_parsing_movemask_u8(streamMaskBytes(hit))
    if mask != 0 {
      let lane = mask.trailingZeroBitCount &>> 2
      let prefixMask = (mask &- 1) & ~mask
      let nonASCII =
        ((stream_parsing_high_movemask_u8(chunk) & prefixMask)
          | stream_parsing_high_movemask_u8(scanned)) != 0
      return StreamStringRun(end: i &+ lane, containsNonASCII: nonASCII)
    }
#else
    let hit = chunk .== quote .| chunk .== backslash .| chunk .< space
    // The shim rather than `any(hit)`, which loses its specialisation when inlined into
    // `consumeStructuralRun` and calls the generic `SIMD.min` per sixteen bytes.
#if arch(x86_64)
    let hitMask = stream_parsing_movemask_x86(streamMaskBytes(hit))
    if hitMask != 0 {
      let lane = hitMask.trailingZeroBitCount
      let prefixHigh = stream_parsing_movemask_x86(chunk) & ((UInt32(1) &<< lane) &- 1)
      return StreamStringRun(
        end: i &+ lane,
        containsNonASCII: (stream_parsing_movemask_x86(scanned) | prefixHigh) != 0
      )
    }
#else
    if any(hit) {
      let lane = streamFirstHitLane(hit)
      let beforeHit = lanes .< SIMD16<UInt8>(repeating: UInt8(truncatingIfNeeded: lane))
      let prefix = SIMD16<UInt8>.zero.replacing(with: chunk, where: beforeHit)
      return StreamStringRun(
        end: i &+ lane,
        containsNonASCII: streamVectorContainsNonASCII(scanned | prefix)
      )
    }
#endif
#endif
    scanned |= chunk
    i &+= streamScannerVectorWidth
  }
#if arch(x86_64)
  // Surviving two blocks is the only evidence that a run is long: `to` is the chunk end, not the
  // run end. The wide scan is `@inline(never)` to keep its register pressure out of this loop.
  if i &+ streamScannerVectorWidth <= to {
    return streamStringRunWide(base: base, from: i, to: to, scanned: scanned)
  }
#endif
  var containsNonASCII = streamVectorContainsNonASCII(scanned)
  while i < to {
    let byte = base.load(fromByteOffset: i, as: UInt8.self)
    if byte == .asciiQuote || byte == .asciiBackslash || byte < .asciiSpace {
      return StreamStringRun(end: i, containsNonASCII: containsNonASCII)
    }
    containsNonASCII = containsNonASCII || byte >= .utf8ContinuationFloor
    i &+= 1
  }
  return StreamStringRun(end: to, containsNonASCII: containsNonASCII)
}

// `streamStringRun` that also stores each block it scans, so string content bound for a buffer is
// read once and skips a variable-length `memmove`. Whole blocks are stored: only the first `staged`
// bytes are good, and what follows them is junk. `staging` can take `room` bytes; once a whole
// block no longer fits in it or before `to`, the rest of the run is scanned without a copy and is
// the caller's to move.
@inlinable
@inline(__always)
package func streamStringRunStaging(
  base: UnsafeRawPointer, from: Int, to: Int, staging: UnsafeMutableRawPointer, room: Int
) -> (run: StreamStringRun, staged: Int) {
  if from < to {
    let first = base.load(fromByteOffset: from, as: UInt8.self)
    if first == .asciiQuote || first == .asciiBackslash || first < .asciiSpace {
      return (StreamStringRun(end: from, containsNonASCII: false), 0)
    }
  }

#if arch(arm64)
  let two = SIMD16<UInt8>(repeating: 2)
  let backslash = SIMD16<UInt8>(repeating: .asciiBackslash)
  let space = SIMD16<UInt8>(repeating: .asciiSpace)
#else
  let quote = SIMD16<UInt8>(repeating: .asciiQuote)
  let backslash = SIMD16<UInt8>(repeating: .asciiBackslash)
  let space = SIMD16<UInt8>(repeating: .asciiSpace)
#if !arch(x86_64)
  let lanes = SIMD16<UInt8>(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15)
#endif
#endif

  var scanned = SIMD16<UInt8>.zero
  var i = from
#if arch(x86_64)
  // Two blocks, so that `streamStringRun` below still escalates a long run to the wide scanner.
  let limit = Swift.min(to, from &+ Swift.min(room, 2 &* streamScannerVectorWidth))
#else
  let limit = Swift.min(to, from &+ room)
#endif
  while i &+ streamScannerVectorWidth <= limit {
    let chunk = base.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
    staging.storeBytes(of: chunk, toByteOffset: i &- from, as: SIMD16<UInt8>.self)
#if arch(arm64)
    let hit = (chunk ^ two) .<= space .| chunk .== backslash
    let mask = stream_parsing_movemask_u8(streamMaskBytes(hit))
    if mask != 0 {
      let lane = mask.trailingZeroBitCount &>> 2
      let prefixMask = (mask &- 1) & ~mask
      let nonASCII =
        ((stream_parsing_high_movemask_u8(chunk) & prefixMask)
          | stream_parsing_high_movemask_u8(scanned)) != 0
      return (
        StreamStringRun(end: i &+ lane, containsNonASCII: nonASCII),
        i &+ lane &- from
      )
    }
#else
    let hit = chunk .== quote .| chunk .== backslash .| chunk .< space
#if arch(x86_64)
    let hitMask = stream_parsing_movemask_x86(streamMaskBytes(hit))
    if hitMask != 0 {
      let lane = hitMask.trailingZeroBitCount
      let prefixHigh = stream_parsing_movemask_x86(chunk) & ((UInt32(1) &<< lane) &- 1)
      return (
        StreamStringRun(
          end: i &+ lane,
          containsNonASCII: (stream_parsing_movemask_x86(scanned) | prefixHigh) != 0
        ),
        i &+ lane &- from
      )
    }
#else
    if any(hit) {
      let lane = streamFirstHitLane(hit)
      let beforeHit = lanes .< SIMD16<UInt8>(repeating: UInt8(truncatingIfNeeded: lane))
      let prefix = SIMD16<UInt8>.zero.replacing(with: chunk, where: beforeHit)
      return (
        StreamStringRun(
          end: i &+ lane,
          containsNonASCII: streamVectorContainsNonASCII(scanned | prefix)
        ),
        i &+ lane &- from
      )
    }
#endif
#endif
    scanned |= chunk
    i &+= streamScannerVectorWidth
  }
  let rest = streamStringRun(base: base, from: i, to: to)
  return (
    StreamStringRun(
      end: rest.end,
      containsNonASCII: rest.containsNonASCII || streamVectorContainsNonASCII(scanned)
    ),
    i &- from
  )
}

// Every JSON whitespace byte is <= 0x20 and every byte that may legally follow one is > 0x20. Keep
// the inlined body this small: inlining the vector scan or peeling a one-byte run cost up to -35%
// on whitespace-free, escape-dense documents, and sending byte-fed input through the vector cost
// twitter -20%. See PROGRESSION.md, "Whitespace: one compare in front of the run scan".
@inlinable
@inline(__always)
package func streamWhitespaceEnd(base: UnsafeRawPointer, from: Int, to: Int) -> Int {
  if from < to, base.load(fromByteOffset: from, as: UInt8.self) > .asciiSpace { return from }
  if to &- from < streamScannerVectorWidth {
    return streamWhitespaceScalarEnd(base: base, from: from, to: to)
  }
  return streamWhitespaceRunEnd(base: base, from: from, to: to)
}

// Also returns the byte that ends the run, so callers that dispatch on it do not reload it. The
// byte is meaningless when `end == to` (reported as zero); every caller must test that first.
@inlinable
@_transparent
package func streamWhitespaceEndByte(
  base: UnsafeRawPointer, from: Int, to: Int
) -> (end: Int, byte: UInt8) {
  if from < to {
    let byte = base.load(fromByteOffset: from, as: UInt8.self)
    if byte > .asciiSpace { return (from, byte) }
  }
  // Not `streamWhitespaceEnd`: the reload below stays on the cold side of the early return instead
  // of becoming a second exit from a shared tail.
  let end =
    to &- from < streamScannerVectorWidth
    ? streamWhitespaceScalarEnd(base: base, from: from, to: to)
    : streamWhitespaceRunEndInline(base: base, from: from, to: to)
  return (end, end < to ? base.load(fromByteOffset: end, as: UInt8.self) : 0)
}

@inlinable
@inline(__always)
package func streamWhitespaceScalarEnd(base: UnsafeRawPointer, from: Int, to: Int) -> Int {
  var i = from
  while i < to {
    let byte = base.load(fromByteOffset: i, as: UInt8.self)
    if byte != .asciiSpace, byte != .asciiTab, byte != .asciiLineFeed,
      byte != .asciiCarriageReturn
    {
      return i
    }
    i &+= 1
  }
  return i
}

// On arm64 one table lookup instead of four compares: the four whitespace bytes have distinct low
// nibbles, so the table returns the one whitespace byte a lane could be. The filler must differ
// from every byte that indexes it: 0x00 does, while 0xFF would match itself at entry fifteen.
@inlinable
@_transparent
package func streamWhitespaceMissMask(_ chunk: SIMD16<UInt8>) -> SIMDMask<SIMD16<Int8>> {
  #if arch(arm64)
    let table = SIMD16<UInt8>(
      0x20, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x09, 0x0A, 0x00, 0x00, 0x0D, 0x00, 0x00
    )
    return chunk .!= stream_parsing_tbl1q_u8(table, chunk & SIMD16<UInt8>(repeating: 0x0F))
  #else
    let space = SIMD16<UInt8>(repeating: .asciiSpace)
    let tab = SIMD16<UInt8>(repeating: .asciiTab)
    let lineFeed = SIMD16<UInt8>(repeating: .asciiLineFeed)
    let carriageReturn = SIMD16<UInt8>(repeating: .asciiCarriageReturn)
    return .!(chunk .== space .| chunk .== tab .| chunk .== lineFeed .| chunk .== carriageReturn)
  #endif
}

// Out of line for the reason `streamWhitespaceEnd` gives: its register pressure slowed parse loops
// that never ran it. LOCKSTEP: `streamWhitespaceRunEndInline` is this body character for character.
@inlinable
@inline(never)
package func streamWhitespaceRunEnd(base: UnsafeRawPointer, from: Int, to: Int) -> Int {
  var i = from
  // Close to half of most documents' whitespace runs are one byte. Keep to two straight-line tests:
  // four cost `citm_catalog` -3.3%, eight -10.0%, and a loop form did not unroll.
  if i < to {
    guard streamIsWhitespace(base.load(fromByteOffset: i, as: UInt8.self)) else { return i }
    i &+= 1
    if i < to {
      guard streamIsWhitespace(base.load(fromByteOffset: i, as: UInt8.self)) else { return i }
      i &+= 1
    }
  }
  while i &+ streamScannerVectorWidth <= to {
    let chunk = base.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
    let miss = streamWhitespaceMissMask(chunk)
#if arch(arm64)
    let mask = stream_parsing_movemask_u8(streamMaskBytes(miss))
    if mask != 0 {
      return i &+ (mask.trailingZeroBitCount &>> 2)
    }
#elseif arch(x86_64)
    let missMask = stream_parsing_movemask_x86(streamMaskBytes(miss))
    if missMask != 0 { return i &+ missMask.trailingZeroBitCount }
#else
    if any(miss) { return i &+ streamFirstHitLane(miss) }
#endif
    i &+= streamScannerVectorWidth
  }
  return streamWhitespaceScalarEnd(base: base, from: i, to: to)
}

// Forced inline for `consumeStructuralRun`, where the call was 16% of `twitter`. LOCKSTEP with
// `streamWhitespaceRunEnd`: a fix to either body belongs in both. `@_transparent` must stay on the
// whole chain (the step, `streamWhitespaceEndByte`, this) because it inlines before the size
// heuristic votes.
@inlinable
@_transparent
package func streamWhitespaceRunEndInline(base: UnsafeRawPointer, from: Int, to: Int) -> Int {
  var i = from
  if i < to {
    guard streamIsWhitespace(base.load(fromByteOffset: i, as: UInt8.self)) else { return i }
    i &+= 1
    if i < to {
      guard streamIsWhitespace(base.load(fromByteOffset: i, as: UInt8.self)) else { return i }
      i &+= 1
    }
  }
  while i &+ streamScannerVectorWidth <= to {
    let chunk = base.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
    let miss = streamWhitespaceMissMask(chunk)
#if arch(arm64)
    let mask = stream_parsing_movemask_u8(streamMaskBytes(miss))
    if mask != 0 {
      return i &+ (mask.trailingZeroBitCount &>> 2)
    }
#elseif arch(x86_64)
    let missMask = stream_parsing_movemask_x86(streamMaskBytes(miss))
    if missMask != 0 { return i &+ missMask.trailingZeroBitCount }
#else
    if any(miss) { return i &+ streamFirstHitLane(miss) }
#endif
    i &+= streamScannerVectorWidth
  }
  return streamWhitespaceScalarEnd(base: base, from: i, to: to)
}


#if arch(x86_64)
// Out of line so that reading `streamHasAVX2` is paid once per escalated run rather than at the
// entry of the inlined scanner.
@inlinable
@inline(never)
package func streamStringRunWide(
  base: UnsafeRawPointer, from: Int, to: Int, scanned: SIMD16<UInt8>
) -> StreamStringRun {
  let soFar = streamVectorContainsNonASCII(scanned)
  if streamHasAVX2 {
    var high: Int32 = 0
    let end = stream_parsing_string_run_avx2(base, from, to, &high)
    return StreamStringRun(end: end, containsNonASCII: soFar || high != 0)
  }
  return streamStringRunNarrow(base: base, from: from, to: to, nonASCIISoFar: soFar)
}

// Reached only without AVX2.
@inlinable
@inline(never)
package func streamStringRunNarrow(
  base: UnsafeRawPointer, from: Int, to: Int, nonASCIISoFar: Bool
) -> StreamStringRun {
  let quote = SIMD16<UInt8>(repeating: .asciiQuote)
  let backslash = SIMD16<UInt8>(repeating: .asciiBackslash)
  let space = SIMD16<UInt8>(repeating: .asciiSpace)

  var scanned = SIMD16<UInt8>.zero
  var i = from
  while i &+ streamScannerVectorWidth <= to {
    let chunk = base.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
    let hit = chunk .== quote .| chunk .== backslash .| chunk .< space
    let hitMask = stream_parsing_movemask_x86(streamMaskBytes(hit))
    if hitMask != 0 {
      let lane = hitMask.trailingZeroBitCount
      let prefixHigh = stream_parsing_movemask_x86(chunk) & ((UInt32(1) &<< lane) &- 1)
      return StreamStringRun(
        end: i &+ lane,
        containsNonASCII: nonASCIISoFar || (stream_parsing_movemask_x86(scanned) | prefixHigh) != 0
      )
    }
    scanned |= chunk
    i &+= streamScannerVectorWidth
  }
  var containsNonASCII = nonASCIISoFar || streamVectorContainsNonASCII(scanned)
  while i < to {
    let byte = base.load(fromByteOffset: i, as: UInt8.self)
    if byte == .asciiQuote || byte == .asciiBackslash || byte < .asciiSpace {
      return StreamStringRun(end: i, containsNonASCII: containsNonASCII)
    }
    containsNonASCII = containsNonASCII || byte >= .utf8ContinuationFloor
    i &+= 1
  }
  return StreamStringRun(end: to, containsNonASCII: containsNonASCII)
}
#endif

// MARK: - Key words

// The load must stay bounded by the span: a key span borrows the parser's input, with no padding
// behind it to overread into. The tail is a ladder, not a vector, because NEON has no masked load.
@inlinable
@inline(__always)
package func streamPaddedWord(base: UnsafeRawPointer, from: Int, to: Int) -> UInt64 {
  let available = to &- from
  if available >= 8 {
    return UInt64(littleEndian: base.loadUnaligned(fromByteOffset: from, as: UInt64.self))
  }
  guard available > 0 else { return 0 }

  var word: UInt64 = 0
  var offset = from
  if available & 4 != 0 {
    word = UInt64(UInt32(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
    offset &+= 4
  }
  if available & 2 != 0 {
    let half = UInt64(UInt16(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt16.self)))
    word |= half << UInt64((offset &- from) &* 8)
    offset &+= 2
  }
  if available & 1 != 0 {
    let byte = UInt64(base.load(fromByteOffset: offset, as: UInt8.self))
    word |= byte << UInt64((offset &- from) &* 8)
  }
  return word
}

extension Span where Element == UInt8 {
  // A matcher must still check the count, even below eight bytes: a JSON key can contain a decoded
  // NUL, which is otherwise indistinguishable from the zero padding.
  @inlinable
  @inline(__always)
  public func _streamPaddedLeadingWord() -> UInt64 {
    self._streamPaddedWord(at: 0)
  }

  @inlinable
  @inline(__always)
  public func _streamPaddedWord(at start: Int) -> UInt64 {
    // A negative start would load from before the span; one past the end is fine, and its word is
    // zero. Generated matchers pass constants, so the check folds wherever this inlines. Moving it
    // into a `@_transparent` wrapper reshuffled the matchers' inlining.
    precondition(start >= 0, "_streamPaddedWord(at:) start is negative")
    return self.withUnsafeBufferPointer { buffer in
      streamPaddedWord(
        base: UnsafeRawPointer(buffer.baseAddress.unsafelyUnwrapped),
        from: start,
        to: buffer.count
      )
    }
  }
}

// MARK: - Key hashing and comparison

// Two accumulators fed from one SIMD16 load, which halves the multiply dependency chain. Nothing
// here is serialised, so the word order only has to agree with itself.
@inlinable
@inline(__always)
package func streamHashBytes(base: UnsafeRawPointer, count: Int) -> UInt64 {
  #if arch(arm64)
    return stream_parsing_hash_bytes_arm64(base, count)
  #else
  let prime0: UInt64 = 0x9E37_79B9_7F4A_7C15
  let prime1: UInt64 = 0xC2B2_AE3D_27D4_EB4F

  var a = prime0 ^ UInt64(UInt(bitPattern: count))
  var b = prime1

  if _fastPath(count <= 8) {
    if count > 0 {
      a = (a ^ streamPaddedWord(base: base, from: 0, to: count)) &* prime0
    }
  } else {
    var i = 0
    while i &+ 16 <= count {
      let block = unsafeBitCast(
        base.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self), to: SIMD2<UInt64>.self
      )
      a = (a ^ block[0]) &* prime0
      b = (b ^ block[1]) &* prime1
      i &+= 16
    }

    if i < count {
      let width = Swift.min(count &- i, 8)
      a = (a ^ streamPaddedWord(base: base, from: i, to: i &+ width)) &* prime0
      i &+= width
      if i < count {
        b = (b ^ streamPaddedWord(base: base, from: i, to: count)) &* prime1
      }
    }
  }

  // Avalanche, so that keys differing in one byte land in different buckets rather than in
  // adjacent ones: the table masks the low bits and linear probing punishes clustering.
  var hash = a ^ b
  hash ^= hash >> 33
  hash = hash &* 0xFF51_AFD7_ED55_8CCD
  hash ^= hash >> 29
  return hash
  #endif
}

// Differences are read as two words because `any(mask)` lowers to an out-of-line reduction call.
@inlinable
@inline(__always)
package func streamBytesEqual(
  _ lhs: UnsafeRawPointer, _ rhs: UnsafeRawPointer, count: Int
) -> Bool {
  var i = 0
  while i &+ 16 <= count {
    let left = lhs.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
    let right = rhs.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
    let difference = unsafeBitCast(left ^ right, to: SIMD2<UInt64>.self)
    guard difference[0] | difference[1] == 0 else { return false }
    i &+= 16
  }
  while i < count {
    let width = Swift.min(count &- i, 8)
    guard streamPaddedWord(base: lhs, from: i, to: i &+ width)
      == streamPaddedWord(base: rhs, from: i, to: i &+ width)
    else { return false }
    i &+= width
  }
  return true
}

// For dictionary keys, usually under sixteen bytes: both ends are loaded and overlap in the middle,
// so every length in a tier costs the same. The word tail of `streamBytesEqual` was 6% of a
// `StreamValue` Twitter parse.
@inlinable
@inline(__always)
package func streamKeyBytesEqual(
  _ lhs: UnsafeRawPointer, _ rhs: UnsafeRawPointer, count: Int
) -> Bool {
  if count >= 16 {
    var i = 0
    while i &+ 16 <= count {
      let left = lhs.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
      let right = rhs.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
      let difference = unsafeBitCast(left ^ right, to: SIMD2<UInt64>.self)
      guard difference[0] | difference[1] == 0 else { return false }
      i &+= 16
    }
    let left = lhs.loadUnaligned(fromByteOffset: count &- 16, as: SIMD16<UInt8>.self)
    let right = rhs.loadUnaligned(fromByteOffset: count &- 16, as: SIMD16<UInt8>.self)
    let difference = unsafeBitCast(left ^ right, to: SIMD2<UInt64>.self)
    return difference[0] | difference[1] == 0
  }
  if count >= 8 {
    let head = lhs.loadUnaligned(as: UInt64.self) ^ rhs.loadUnaligned(as: UInt64.self)
    let tail =
      lhs.loadUnaligned(fromByteOffset: count &- 8, as: UInt64.self)
      ^ rhs.loadUnaligned(fromByteOffset: count &- 8, as: UInt64.self)
    return head | tail == 0
  }
  if count >= 4 {
    let head = lhs.loadUnaligned(as: UInt32.self) ^ rhs.loadUnaligned(as: UInt32.self)
    let tail =
      lhs.loadUnaligned(fromByteOffset: count &- 4, as: UInt32.self)
      ^ rhs.loadUnaligned(fromByteOffset: count &- 4, as: UInt32.self)
    return head | tail == 0
  }
  if count == 0 { return true }
  // One to three bytes: the first, the middle and the last cover all of them.
  let first = lhs.load(as: UInt8.self) ^ rhs.load(as: UInt8.self)
  let middle =
    lhs.load(fromByteOffset: count &>> 1, as: UInt8.self)
    ^ rhs.load(fromByteOffset: count &>> 1, as: UInt8.self)
  let last =
    lhs.load(fromByteOffset: count &- 1, as: UInt8.self)
    ^ rhs.load(fromByteOffset: count &- 1, as: UInt8.self)
  return first | middle | last == 0
}

// Ordered as `memcmp`: negative, zero or positive.
@inlinable
@inline(__always)
package func streamCompareBytes(
  _ lhs: UnsafeRawPointer, _ rhs: UnsafeRawPointer, count: Int
) -> Int {
  var i = 0
  while i &+ 16 <= count {
    let left = lhs.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
    let right = rhs.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
    let difference = unsafeBitCast(left ^ right, to: SIMD2<UInt64>.self)
    if difference[0] | difference[1] != 0 {
      let half = difference[0] == 0 ? 1 : 0
      let bits = UInt64(littleEndian: difference[half])
      let lane = half &* 8 &+ bits.trailingZeroBitCount / 8
      return left[lane] < right[lane] ? -1 : 1
    }
    i &+= 16
  }
  while i < count {
    let width = Swift.min(count &- i, 8)
    let left = streamPaddedWord(base: lhs, from: i, to: i &+ width)
    let right = streamPaddedWord(base: rhs, from: i, to: i &+ width)
    let difference = left ^ right
    if difference != 0 {
      let shift = difference.trailingZeroBitCount & ~7
      let leftByte = UInt8(truncatingIfNeeded: left >> shift)
      let rightByte = UInt8(truncatingIfNeeded: right >> shift)
      return leftByte < rightByte ? -1 : 1
    }
    i &+= width
  }
  return 0
}

// The offset of the first unequal byte, or `count` when every byte agrees.
@inlinable
@inline(__always)
package func streamFirstDifference(
  _ lhs: UnsafeRawPointer, _ rhs: UnsafeRawPointer, count: Int
) -> Int {
  var i = 0
  while i &+ 16 <= count {
    let left = lhs.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
    let right = rhs.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
    let difference = unsafeBitCast(left ^ right, to: SIMD2<UInt64>.self)
    if difference[0] | difference[1] != 0 {
      let half = difference[0] == 0 ? 1 : 0
      let bits = UInt64(littleEndian: difference[half])
      return i &+ half &* 8 &+ bits.trailingZeroBitCount &>> 3
    }
    i &+= 16
  }
  while i < count {
    let width = Swift.min(count &- i, 8)
    let difference = streamPaddedWord(base: lhs, from: i, to: i &+ width)
      ^ streamPaddedWord(base: rhs, from: i, to: i &+ width)
    if difference != 0 { return i &+ difference.trailingZeroBitCount &>> 3 }
    i &+= width
  }
  return count
}

// Tested once at the end: a caller that finds a non-ASCII byte decodes the whole text anyway, so
// stopping early saves little.
@inlinable
@inline(__always)
package func streamBytesAreASCII(_ base: UnsafeRawPointer, count: Int) -> Bool {
  var i = 0
  var lanes = SIMD16<UInt8>.zero
  while i &+ 16 <= count {
    lanes |= base.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
    i &+= 16
  }
  var tail: UInt64 = 0
  while i < count {
    let width = Swift.min(count &- i, 8)
    tail |= streamPaddedWord(base: base, from: i, to: i &+ width)
    i &+= width
  }
  let words = unsafeBitCast(lanes, to: SIMD2<UInt64>.self)
  return (words[0] | words[1] | tail) & 0x8080_8080_8080_8080 == 0
}

@inlinable
@inline(__always)
package func streamBytesAreASCII(_ buffer: UnsafeBufferPointer<UInt8>, from offset: Int) -> Bool {
  guard offset < buffer.count, let base = buffer.baseAddress else { return true }
  return streamBytesAreASCII(UnsafeRawPointer(base + offset), count: buffer.count &- offset)
}

// MARK: - Number scanning

// The scan is greedy: where the characters may sit is the whole-token parse's business, which keeps
// this stateless and lets one vector test the whole number class. Trap: on a bitcast mask `all()`
// silently deoptimises.
@inlinable
@inline(__always)
package func streamNumberRunEnd(base: UnsafeRawPointer, from: Int, to: Int) -> Int {
  #if arch(arm64)
    return streamNumberRunEndShimmed(base: base, from: from, to: to)
  #else
    return streamNumberRunEndScalar(base: base, from: from, to: to)
  #endif
}

// Reachable with the arm64 fast path forced off, so tests can hold it to the same oracle as the
// vector path on a machine that has both.
@inlinable
@inline(never)
package func streamNumberRunEndPortable(base: UnsafeRawPointer, from: Int, to: Int) -> Int {
  streamNumberRunEndScalar(base: base, from: from, to: to)
}

// bit0 digit-possible, bit1 dot-possible, bit2 plus-possible, bit3 dash-possible, bit4
// E/e-possible. Indexed by a byte's high nibble.
@inlinable
package var streamNumberClassHighTable: SIMD16<UInt8> {
  SIMD16<UInt8>(0, 0, 0b0_1110, 0b0_0001, 0b1_0000, 0, 0b1_0000, 0, 0, 0, 0, 0, 0, 0, 0, 0)
}

// Indexed by a byte's low nibble. Low nibble 5 carries both the digit ('5' is 0x35) and the E/e
// (0x45, 0x65) bits; the high table resolves which applies, or neither, as for '%' (0x25).
@inlinable
package var streamNumberClassLowTable: SIMD16<UInt8> {
  SIMD16<UInt8>(
    0b0_0001, 0b0_0001, 0b0_0001, 0b0_0001, 0b0_0001, 0b1_0001, 0b0_0001, 0b0_0001,
    0b0_0001, 0b0_0001, 0, 0b0_0100, 0, 0b0_1000, 0b0_0010, 0
  )
}

#if arch(arm64)
  @inlinable
  @inline(__always)
  package func streamNumberRunEndShimmed(base: UnsafeRawPointer, from: Int, to: Int) -> Int {
    var i = from
    let highTable = streamNumberClassHighTable
    let lowTable = streamNumberClassLowTable
    let nibbleMask = SIMD16<UInt8>(repeating: 0x0F)
    while i &+ streamScannerVectorWidth <= to {
      let chunk = base.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
      let high = stream_parsing_tbl1q_u8(highTable, chunk &>> 4)
      let low = stream_parsing_tbl1q_u8(lowTable, chunk & nibbleMask)
      let hitBytes = vtstq_u8(high, low)
      // The bound check *is* the terminator test: an all-ones mask has no terminator, and its
      // complement's trailing zero count, 64, gives lane 16. Testing the mask first leaves
      // `mvn`/`rbit`/`clz` after the branch, which a short token pays in full.
      let lane = (~stream_parsing_movemask_u8(hitBytes)).trailingZeroBitCount &>> 2
      if lane < streamScannerVectorWidth { return i &+ lane }
      i &+= streamScannerVectorWidth
    }
    return streamNumberRunEndTail(base: base, from: i, to: to)
  }
#endif

@inlinable
@inline(__always)
package func streamNumberRunEndScalar(base: UnsafeRawPointer, from: Int, to: Int) -> Int {
  var i = from
  let zero = SIMD16<UInt8>(repeating: .asciiZero)
  let ten = SIMD16<UInt8>(repeating: 10)
  let dot = SIMD16<UInt8>(repeating: .asciiDot)
  let lowerE = SIMD16<UInt8>(repeating: .asciiLowerE)
  let caseBit = SIMD16<UInt8>(repeating: 0x20)
  let plus = SIMD16<UInt8>(repeating: .asciiPlus)
  let dash = SIMD16<UInt8>(repeating: .asciiDash)
  while i &+ streamScannerVectorWidth <= to {
    let chunk = base.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
    var hit = (chunk &- zero) .< ten .| chunk .== dot
    hit .|= (chunk | caseBit) .== lowerE
    hit .|= chunk .== plus
    hit .|= chunk .== dash
#if arch(x86_64)
    let missMask = (~stream_parsing_movemask_x86(streamMaskBytes(hit))) & 0xFFFF
    if missMask != 0 { return i &+ missMask.trailingZeroBitCount }
#else
    if !all(hit) {
      // Not a `uminv` reduction, whose dependent latency a short number pays in full: this form was
      // +10.5% on `citm_catalog`.
      return i &+ streamFirstHitLane(.!hit)
    }
#endif
    i &+= streamScannerVectorWidth
  }
  return streamNumberRunEndTail(base: base, from: i, to: to)
}

@inlinable
@inline(__always)
package func streamNumberRunEndTail(base: UnsafeRawPointer, from: Int, to: Int) -> Int {
  var i = from
  while i < to {
    let byte = base.load(fromByteOffset: i, as: UInt8.self)
    let isNumber =
      byte &- .asciiZero < 10 || byte == .asciiDot || byte == .asciiDash || byte == .asciiPlus
      || (byte | 0x20) == .asciiLowerE
    if !isNumber { return i }
    i &+= 1
  }
  return to
}

// '0'-biased bytes combine pairwise, widening only where the next place value needs it. Every stage
// is exact, so the block agrees with the scalar loop. `streamAccumulateDigits` uses SWAR instead
// because its class test is also the conversion's input. See PROGRESSION.md, "Landed: a number's
// digit runs finish in one SWAR word".
@inlinable
@inline(__always)
package func streamParseEightDigits(_ chunk: SIMD8<UInt8>) -> UInt64 {
  streamParseEightDigitValues(chunk &- SIMD8<UInt8>(repeating: .asciiZero))
}

// `digits` are already biased, for a caller that has masked junk lanes to zero and so cannot hand
// over ASCII.
@inlinable
@inline(__always)
package func streamParseEightDigitValues(_ digits: SIMD8<UInt8>) -> UInt64 {
  let pairs = SIMD4<UInt16>(truncatingIfNeeded: digits.evenHalf &* 10 &+ digits.oddHalf)
  let quads = pairs.evenHalf &* 100 &+ pairs.oddHalf
  return UInt64(quads[0]) &* 10_000 &+ UInt64(quads[1])
}

// One 64-bit compare over a 0/1 lane vector because `all(mask)` lowers to an out-of-line
// `SIMD.max()` call, which also forces a stack frame onto the caller's loop. The comparand is
// byte-symmetric, so the bitcast is endian-independent.
@inlinable
@inline(__always)
package func streamIsEightDigits(_ chunk: SIMD8<UInt8>) -> Bool {
  let over = (chunk &- SIMD8<UInt8>(repeating: .asciiZero)) .>= SIMD8<UInt8>(repeating: 10)
  let lanes = SIMD8<UInt8>(repeating: 1).replacing(with: 0, where: over)
  return unsafeBitCast(lanes, to: UInt64.self) == 0x0101_0101_0101_0101
}

// `biased` and `nonDigit` are `streamDigitClass(word)`. The caller guarantees `nonDigit != 0`, so
// the count returned is 0...7.
//
// The leading digits are shifted to the top of the word, the alignment the eight-digit conversion
// wants, with zeros below. The shift is split in two because a count of zero has to shift by 64,
// which a masking shift would turn into no shift at all.
@inlinable
@inline(__always)
package func streamAccumulateLeadingDigits(
  biased: UInt64, nonDigit: UInt64, into magnitude: inout UInt64
) -> Int {
  let bits = nonDigit.trailingZeroBitCount & 0x38
  let value = streamEightDigitValue((biased &<< UInt64(truncatingIfNeeded: 63 &- bits)) &<< 1)
  magnitude =
    magnitude &* stream_parsing_pow10_u64(UInt32(truncatingIfNeeded: bits &>> 3)) &+ value
  return bits &>> 3
}

// `nonDigit` has bit 7 set in the first byte that is not a numeral, exactly: a byte below `'0'`
// borrows, and one at or above `0x8A` carries, only into the bytes *above* it. Those may be flagged
// spuriously, so nothing may read past the first.
@inlinable
@inline(__always)
package func streamDigitClass(_ word: UInt64) -> (biased: UInt64, nonDigit: UInt64) {
  let biased = word &- 0x3030_3030_3030_3030
  return (biased, ((biased &+ 0x7676_7676_7676_7676) | biased) & 0x8080_8080_8080_8080)
}

// Eight digit values, most significant in the lowest byte, combined in three multiply-shift stages.
@inlinable
@inline(__always)
package func streamEightDigitValue(_ digits: UInt64) -> UInt64 {
  var value = (digits &* 2561) >> 8
  value = ((value & 0x00FF_00FF_00FF_00FF) &* 6_553_601) >> 16
  return ((value & 0x0000_FFFF_0000_FFFF) &* 42_949_672_960_001) >> 32
}

// One class test per word serves both outcomes: a full block, or the run's leading numerals. With
// fewer than eight bytes left, the eight *ending* at `to` are loaded instead (already consumed
// input, so readable when `to >= 8`) and shifted down; the zeros shifted in end the run. Only a
// buffer shorter than eight bytes takes the byte loop.
@inlinable
@inline(__always)
package func streamAccumulateDigits(
  base: UnsafeRawPointer, from: Int, to: Int, into magnitude: inout UInt64,
  oneByteStep: Bool = false
) -> Int {
  var index = from
  while index &+ 8 <= to {
    let word = UInt64(littleEndian: base.loadUnaligned(fromByteOffset: index, as: UInt64.self))
    let (biased, nonDigit) = streamDigitClass(word)
    guard nonDigit == 0 else {
      return index &+ streamAccumulateLeadingDigits(
        biased: biased, nonDigit: nonDigit, into: &magnitude)
    }
    magnitude = magnitude &* 100_000_000 &+ streamEightDigitValue(biased)
    index &+= 8
  }
  guard index < to else { return index }
  // One byte left (CITM's nine-digit ids) is cheaper as one step than as a word. Only the integer
  // segment asks for it: a fraction's tail is longer.
  if oneByteStep, to &- index == 1 {
    let digit = base.load(fromByteOffset: index, as: UInt8.self) &- .asciiZero
    guard digit < 10 else { return index }
    magnitude = magnitude &* 10 &+ UInt64(digit)
    return to
  }
  if to >= 8 {
    let word =
      UInt64(littleEndian: base.loadUnaligned(fromByteOffset: to &- 8, as: UInt64.self))
      &>> UInt64(truncatingIfNeeded: 8 &* (8 &- (to &- index)))
    let (biased, nonDigit) = streamDigitClass(word)
    return index &+ streamAccumulateLeadingDigits(
      biased: biased, nonDigit: nonDigit, into: &magnitude)
  }
  while index < to {
    let digit = base.load(fromByteOffset: index, as: UInt8.self) &- .asciiZero
    guard digit < 10 else { break }
    magnitude = magnitude &* 10 &+ UInt64(digit)
    index &+= 1
  }
  return index
}

// `\u` as one little-endian halfword, read back through `UInt16(littleEndian:)`, so the second
// escape of a surrogate pair is tested with one load and one compare.
@inlinable
package var streamUnicodeEscapePrefix: UInt16 {
  UInt16(UInt8.asciiBackslash) | (UInt16(UInt8.asciiLowerU) << 8)
}

// SWAR in one general-purpose register, so the result never crosses from a vector register. A range
// is tested by adding a bias that carries into a byte's top bit exactly when the byte is at or past
// the bound; a byte at or above 0x80 fails on its own top bit, whatever it carried into its
// neighbour. Only the letter test folds case: folding the digits would admit 0x10...0x19. Bit 6 is
// set on letters only, which is where their extra nine comes from.
@inlinable
@inline(__always)
package func streamHexQuad(base: UnsafeRawPointer, from: Int) -> UInt32? {
  let bytes = UInt32(littleEndian: base.loadUnaligned(fromByteOffset: from, as: UInt32.self))
  let tops: UInt32 = 0x8080_8080
  let folded = bytes | 0x2020_2020
  // `b + 0x50` reaches 0x80 at '0'; `b + 0x46` at ':'. `f + 0x1F` at 'a'; `f + 0x19` at 'g'.
  let digit = (bytes &+ 0x5050_5050) & ~(bytes &+ 0x4646_4646)
  let letter = (folded &+ 0x1F1F_1F1F) & ~(folded &+ 0x1919_1919)
  guard (digit | letter) & ~bytes & tops == tops else { return nil }
  let nibbles = (bytes & 0x0F0F_0F0F) &+ ((bytes >> 6) & 0x0101_0101) &* 9
  // First character is the low byte and the most significant digit: pair each even byte with
  // the odd byte above it, then put the two pairs in order.
  let pairs = (nibbles << 4) | (nibbles >> 8)
  return ((pairs & 0xFF) << 8) | ((pairs >> 16) & 0xFF)
}

// Zero means "not a simple escape", which is safe because no valid one decodes to NUL; the parser
// handles `u` first. A `StaticString` puts the 128 bytes in read-only storage, as the
// one-allocation path and Embedded need.
// swift-format-ignore
@usableFromInline
let streamSimpleEscapeTable: StaticString = """
\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\"\0\0\0\0\0\
\0\0\0\0\0\0\0/\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\
\0\0\0\0\0\0\0\0\0\0\0\0\\\0\0\0\0\0\u{8}\0\0\0\u{c}\0\0\0\0\0\0\0\u{a}\0\0\0\
\u{d}\0\u{9}\0\0\0\0\0\0\0\0\0\0\0
"""

@inlinable
@inline(__always)
package func streamDecodeSimpleEscape(_ byte: UInt8) -> UInt8? {
  guard byte < 128 else { return nil }
  let decoded = streamSimpleEscapeTable.utf8Start[Int(byte)]
  return decoded == 0 ? nil : decoded
}

// MARK: - UTF-8 validation

// Keiser and Lemire's lookup validator ("Validating UTF-8 In Less Than One Instruction Per Byte"):
// three nibble-indexed error-class tables. It answers only valid or not; the scalar walk locates
// the byte, keeping error offsets where `ErrorOffsetTests` pins them.

@usableFromInline
package enum StreamUTF8ErrorClass {
  @usableFromInline package static let tooShort: UInt8 = 1 << 0
  @usableFromInline package static let tooLong: UInt8 = 1 << 1
  @usableFromInline package static let overlong3: UInt8 = 1 << 2
  @usableFromInline package static let tooLarge: UInt8 = 1 << 3
  @usableFromInline package static let surrogate: UInt8 = 1 << 4
  @usableFromInline package static let overlong2: UInt8 = 1 << 5
  @usableFromInline package static let tooLarge1000: UInt8 = 1 << 6
  @usableFromInline package static let overlong4: UInt8 = 1 << 6
  @usableFromInline package static let twoContinuations: UInt8 = 1 << 7
  @usableFromInline package static let carry: UInt8 = tooShort | tooLong | twoContinuations
}

// Indexed by the high nibble of the previous byte.
@inlinable
package var streamUTF8PreviousHighTable: SIMD16<UInt8> {
  typealias C = StreamUTF8ErrorClass
  return SIMD16<UInt8>(
    C.tooLong, C.tooLong, C.tooLong, C.tooLong, C.tooLong, C.tooLong, C.tooLong, C.tooLong,
    C.twoContinuations, C.twoContinuations, C.twoContinuations, C.twoContinuations,
    C.tooShort | C.overlong2,
    C.tooShort,
    C.tooShort | C.overlong3 | C.surrogate,
    C.tooShort | C.tooLarge | C.tooLarge1000 | C.overlong4
  )
}

// Indexed by the low nibble of the previous byte.
@inlinable
package var streamUTF8PreviousLowTable: SIMD16<UInt8> {
  typealias C = StreamUTF8ErrorClass
  return SIMD16<UInt8>(
    C.carry | C.overlong3 | C.overlong2 | C.overlong4,
    C.carry | C.overlong2,
    C.carry, C.carry,
    C.carry | C.tooLarge,
    C.carry | C.tooLarge | C.tooLarge1000,
    C.carry | C.tooLarge | C.tooLarge1000,
    C.carry | C.tooLarge | C.tooLarge1000,
    C.carry | C.tooLarge | C.tooLarge1000,
    C.carry | C.tooLarge | C.tooLarge1000,
    C.carry | C.tooLarge | C.tooLarge1000,
    C.carry | C.tooLarge | C.tooLarge1000,
    C.carry | C.tooLarge | C.tooLarge1000,
    C.carry | C.tooLarge | C.tooLarge1000 | C.surrogate,
    C.carry | C.tooLarge | C.tooLarge1000,
    C.carry | C.tooLarge | C.tooLarge1000
  )
}

// Indexed by the high nibble of the current byte.
@inlinable
package var streamUTF8CurrentHighTable: SIMD16<UInt8> {
  typealias C = StreamUTF8ErrorClass
  return SIMD16<UInt8>(
    C.tooShort, C.tooShort, C.tooShort, C.tooShort, C.tooShort, C.tooShort, C.tooShort, C.tooShort,
    C.tooLong | C.overlong2 | C.twoContinuations | C.overlong3 | C.tooLarge1000 | C.overlong4,
    C.tooLong | C.overlong2 | C.twoContinuations | C.overlong3 | C.tooLarge,
    C.tooLong | C.overlong2 | C.twoContinuations | C.surrogate | C.tooLarge,
    C.tooLong | C.overlong2 | C.twoContinuations | C.surrogate | C.tooLarge,
    C.tooShort, C.tooShort, C.tooShort, C.tooShort
  )
}

@inlinable
@inline(__always)
package func streamVectorIsNonZero(_ bytes: SIMD16<UInt8>) -> Bool {
  let words = unsafeBitCast(bytes, to: SIMD2<UInt64>.self)
  return words[0] | words[1] != 0
}

// 0xFF where set, 0x00 where not.
@inlinable
@inline(__always)
package func streamMaskBytes(_ mask: SIMDMask<SIMD16<Int8>>) -> SIMD16<UInt8> {
  unsafeBitCast(mask, to: SIMD16<UInt8>.self)
}

// `previous1`, `previous2` and `previous3` are the views one, two and three bytes before `current`.
#if arch(arm64)
  @inlinable
  @inline(__always)
  package func streamUTF8BlockErrorsShimmed(
    current: SIMD16<UInt8>,
    previous1: SIMD16<UInt8>,
    previous2: SIMD16<UInt8>,
    previous3: SIMD16<UInt8>
  ) -> SIMD16<UInt8> {
    stream_parsing_utf8_block_errors(
      current, previous1, previous2, previous3,
      streamUTF8PreviousHighTable, streamUTF8PreviousLowTable, streamUTF8CurrentHighTable
    )
  }

#endif

@inlinable
@inline(__always)
package func streamUTF8BlockIsInvalidPortable(
  current: SIMD16<UInt8>,
  previous1: SIMD16<UInt8>,
  previous2: SIMD16<UInt8>,
  previous3: SIMD16<UInt8>
) -> Bool {
  let mustContinue =
    previous2 .>= SIMD16<UInt8>(repeating: .utf8ThreeByteFloor)
    .| previous3 .>= SIMD16<UInt8>(repeating: .utf8FourByteFloor)
  let isContinuation =
    current .>= SIMD16<UInt8>(repeating: .utf8ContinuationFloor)
    .& current .< SIMD16<UInt8>(repeating: .utf8TwoByteFloor)
  let needsContinuation =
    previous1 .>= SIMD16<UInt8>(repeating: .utf8TwoByteFloor) .| mustContinue
  var invalid = isContinuation .^ needsContinuation
  // Leads that exist in no valid sequence: C0, C1 (overlong two byte) and F5 and above.
  invalid .|= (current &- SIMD16<UInt8>(repeating: .utf8TwoByteFloor)) .< SIMD16<UInt8>(repeating: 2)
  invalid .|= current .> SIMD16<UInt8>(repeating: .utf8MaximumLead)
  // The four second-byte constraints: overlong three and four byte forms, encoded surrogates, and
  // scalars past U+10FFFF. A following byte that is not a continuation has already failed above.
  invalid .|= previous1 .== SIMD16<UInt8>(repeating: .utf8ThreeByteFloor)
    .& current .< SIMD16<UInt8>(repeating: .utf8ThreeByteLowerBound)
  invalid .|= previous1 .== SIMD16<UInt8>(repeating: .utf8SurrogateLead)
    .& current .> SIMD16<UInt8>(repeating: .utf8SurrogateCeiling)
  invalid .|= previous1 .== SIMD16<UInt8>(repeating: .utf8FourByteFloor)
    .& current .< SIMD16<UInt8>(repeating: .utf8FourByteLowerBound)
  invalid .|= previous1 .== SIMD16<UInt8>(repeating: .utf8MaximumLead)
    .& current .> SIMD16<UInt8>(repeating: .utf8MaximumSecond)
  return streamVectorIsNonZero(streamMaskBytes(invalid))
}

// True when `[from, to)` is well formed UTF-8 in full: no sequence may run past `to`, and nothing
// before `from` is part of one. Requires `[0, to)` of `base` readable.
#if arch(arm64)
  @inlinable
  @inline(__always)
  package func streamValidateUTF8Shimmed(base: UnsafeRawPointer, from: Int, to: Int) -> Bool {
    stream_parsing_utf8_validate_neon(
      base, from, to,
      streamUTF8PreviousHighTable, streamUTF8PreviousLowTable, streamUTF8CurrentHighTable
    ) != 0
  }
#endif


// MARK: - Short integer kernel

// An unsigned integer of one to eight numerals, or `nil` if the token is not that shape. The load
// is the eight bytes *ending* at the token: already consumed input, so `end >= 8` makes it safe,
// and the masked-off bytes become leading zeros. Mask before bias, or `0x30` borrows in.
@inlinable
@inline(__always)
package func streamShortInteger(base: UnsafeRawPointer, from: Int, end: Int) -> UInt64? {
  let word = UInt64(littleEndian: base.loadUnaligned(fromByteOffset: end &- 8, as: UInt64.self))
  let shift = UInt64(truncatingIfNeeded: 8 &* (8 &- (end &- from)))
  // `&<<`, not the smart shift: the compiler cannot see that `shift` is 0...56 and emits the
  // over-shift defence in front of the `and` everything waits on (`Canada` +9.7% without it). The
  // bounds are asserted, not guarded: hoisting the lower bound into the callers cost `Qwen` -3.3%,
  // and `end >= 8` lives in their entry guards.
  assert(end >= 8 && end > from && end &- from <= 8)
  let keep = UInt64.max &<< shift
  let biased = (word & keep) &- (0x3030_3030_3030_3030 & keep)
  let bad = ((biased &+ 0x7676_7676_7676_7676) | biased) & 0x8080_8080_8080_8080
  guard bad == 0 else { return nil }
  var value = (biased &* 2561) >> 8
  value = ((value & 0x00FF_00FF_00FF_00FF) &* 6_553_601) >> 16
  value = ((value & 0x0000_FFFF_0000_FFFF) &* 42_949_672_960_001) >> 32
  return value & 0xFFFF_FFFF
}
