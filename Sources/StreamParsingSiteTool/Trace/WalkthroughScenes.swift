import Foundation
import StreamParsingShims

@testable import StreamParsingCore

// The kernels, stepped out over the bytes the parser actually ran them on.
//
// Each function here takes the buffer a `parse` call was handed (or the parser's own buffer, for a
// token a chunk cut) and the offset the parser called the kernel at. The intermediates are
// mirrored with the same `package` primitives the kernel is built from, and every one of these
// also calls the shipped kernel over the same bytes; the caller compares that answer with what
// the parse did.

/// The bytes one kernel call could see: `count` real bytes, then slack the kernels' whole-register
/// loads may touch but never report on.
struct KernelBytes {
  var storage: [UInt8]
  var count: Int
  /// Where byte 0 sits in the document, or nil for the parser's buffer.
  var origin: Int?

  init(_ bytes: some Sequence<UInt8>, origin: Int?) {
    self.storage = Array(bytes)
    self.count = self.storage.count
    self.storage.append(contentsOf: repeatElement(0x20, count: 32))
    self.origin = origin
  }

  subscript(index: Int) -> UInt8 { self.storage[index] }

  func withBase<T>(_ body: (UnsafeRawPointer) throws -> T) rethrows -> T {
    try self.storage.withUnsafeBytes { try body($0.baseAddress!) }
  }
}

typealias W = WalkthroughTrace

enum WalkthroughScenes {
  // MARK: - Whitespace

  /// The whitespace table, recovered from the shipped predicate rather than copied: entry `n` is
  /// the whitespace byte whose low nibble is `n`, or zero.
  static let whitespaceTable: [UInt8] = {
    var entries = [UInt8](repeating: 0, count: 16)
    for byte in UInt8.min...UInt8.max where streamIsWhitespace(byte) {
      entries[Int(byte & 0x0F)] = byte
    }
    return entries
  }()

  static func whitespace(_ bytes: KernelBytes, from: Int) -> (scene: W.Whitespace, end: Int) {
    let to = bytes.count
    let end = bytes.withBase { streamWhitespaceEnd(base: $0, from: from, to: to) }
    let table = Self.whitespaceTable
    let lanes = (from..<min(from + 16, to)).map { offset -> W.WhitespaceLane in
      let byte = bytes[offset]
      return W.WhitespaceLane(
        offset: offset, byte: byte, index: Int(byte & 0x0F), entry: table[Int(byte & 0x0F)],
        isWhitespace: streamIsWhitespace(byte))
    }
    return (
      W.Whitespace(
        from: from, to: to, end: end, path: to - from < 16 ? "scalar" : "vector", lanes: lanes,
        table: table), end
    )
  }

  // MARK: - String run

  /// Mirrors `streamStringRun` block by block. `shipped` is the real kernel's answer over the
  /// same bytes; `agrees` is the mirror reaching it.
  static func stringRun(_ bytes: KernelBytes, from: Int) -> (
    scene: W.StringRun, shipped: StreamStringRun, agrees: Bool
  ) {
    let to = bytes.count
    let quote: UInt8 = 0x22
    let backslash: UInt8 = 0x5C
    let space: UInt8 = 0x20

    var blocks: [W.StringRunBlock] = []
    var tail: [W.StringRunTail] = []
    var end = to
    var containsNonASCII = false
    var peeled = false

    bytes.withBase { base in
      var scanned = SIMD16<UInt8>.zero
      var i = from
      var finished = false

      // The one-byte peel at the top of the kernel: a terminator in lane 0 never reaches a vector.
      if from < to {
        let first = bytes[from]
        if first == quote || first == backslash || first < space {
          end = from
          finished = true
          peeled = true
        }
      }

      while !finished, i + 16 <= to {
        let chunk = base.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
        let isQuote = chunk .== SIMD16<UInt8>(repeating: quote)
        let isBackslash = chunk .== SIMD16<UInt8>(repeating: backslash)
        let isControl = chunk .< SIMD16<UInt8>(repeating: space)
        let hit = isQuote .| isBackslash .| isControl
        let lane = streamFirstHitLane(hit)
        let anyHit = lane < 16

        var scannedAfter = scanned
        if anyHit {
          // Only the bytes before the terminator count towards the non-ASCII answer.
          let lanes = SIMD16<UInt8>(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15)
          let beforeHit = lanes .< SIMD16<UInt8>(repeating: UInt8(truncatingIfNeeded: lane))
          scannedAfter = scanned | SIMD16<UInt8>.zero.replacing(with: chunk, where: beforeHit)
        } else {
          scannedAfter = scanned | chunk
        }

        blocks.append(
          W.StringRunBlock(
            offset: i, bytes: (0..<16).map { chunk[$0] }, isQuote: (0..<16).map { isQuote[$0] },
            isBackslash: (0..<16).map { isBackslash[$0] },
            isControl: (0..<16).map { isControl[$0] }, hit: (0..<16).map { hit[$0] },
            anyHit: anyHit, hitLane: lane, scannedAfter: (0..<16).map { scannedAfter[$0] },
            nonASCIIAfter: streamVectorContainsNonASCII(scannedAfter)))

        scanned = scannedAfter
        if anyHit {
          end = i + lane
          containsNonASCII = streamVectorContainsNonASCII(scanned)
          finished = true
          break
        }
        i += 16
      }

      if !finished {
        containsNonASCII = streamVectorContainsNonASCII(scanned)
        while i < to {
          let byte = bytes[i]
          let terminates = byte == quote || byte == backslash || byte < space
          tail.append(W.StringRunTail(offset: i, byte: byte, terminates: terminates))
          if terminates { break }
          containsNonASCII = containsNonASCII || byte >= 0x80
          i += 1
        }
        end = tail.last?.terminates == true ? tail.last!.offset : to
      }
    }

    let shipped = bytes.withBase { streamStringRun(base: $0, from: from, to: to) }
    let stoppedOn: String
    if shipped.end >= to {
      stoppedOn = "chunkEnd"
    } else {
      switch bytes[shipped.end] {
      case quote: stoppedOn = "quote"
      case backslash: stoppedOn = "backslash"
      default: stoppedOn = "control"
      }
    }
    return (
      W.StringRun(
        from: from, to: to, end: shipped.end, peeled: peeled, blocks: blocks, tail: tail,
        containsNonASCII: shipped.containsNonASCII, stoppedOn: stoppedOn),
      shipped, shipped.end == end && shipped.containsNonASCII == containsNonASCII
    )
  }

  // MARK: - UTF-8

  private static let utf8ClassNames: [(UInt8, String)] = {
    typealias C = StreamUTF8ErrorClass
    return [
      (C.tooShort, "too short"), (C.tooLong, "too long"), (C.overlong3, "overlong 3-byte"),
      (C.tooLarge, "too large"), (C.surrogate, "surrogate"), (C.overlong2, "overlong 2-byte"),
      (C.tooLarge1000, "too large / overlong 4-byte"), (C.twoContinuations, "two continuations")
    ]
  }()

  /// The first block of a non-ASCII run through the validator's three lookups. `agrees` is the
  /// mirror's verdict matching the shipped block test and the shipped whole-run validator.
  static func utf8(_ bytes: KernelBytes, from: Int, to: Int) -> (scene: W.UTF8, agrees: Bool) {
    let previousHigh = streamUTF8PreviousHighTable
    let previousLow = streamUTF8PreviousLowTable
    let currentHigh = streamUTF8CurrentHighTable
    let length = min(16, to - from)

    // Three leading zero bytes, the layout `streamValidateUTF8Scalar` builds, so the shifted views
    // are loads at -1, -2 and -3. Bytes past the run are zero: ASCII, which ends any sequence.
    var scratch: [UInt8] = [0, 0, 0] + (from..<(from + length)).map { bytes[$0] }
    scratch.append(contentsOf: repeatElement(0x00, count: 32))

    var lanes: [W.UTF8Lane] = []
    for lane in 0..<16 {
      let current = scratch[3 + lane]
      let p1 = scratch[2 + lane]
      let p2 = scratch[1 + lane]
      let p3 = scratch[lane]
      let hi = previousHigh[Int(p1 >> 4)]
      let lo = previousLow[Int(p1 & 0x0F)]
      let cur = currentHigh[Int(current >> 4)]
      let special = hi & lo & cur
      let third = p2 &- Swift.min(p2, 0x60)
      let fourth = p3 &- Swift.min(p3, 0x70)
      let mustContinue = (third | fourth) & 0x80
      lanes.append(
        W.UTF8Lane(
          lane: lane, byte: current, previous1: p1, previous2: p2, previous3: p3,
          indices: [Int(p1 >> 4), Int(p1 & 0x0F), Int(current >> 4)], values: [hi, lo, cur],
          special: special, mustContinue: mustContinue, error: special ^ mustContinue,
          role: Self.utf8Role(current), live: lane < length))
    }

    let blockInvalid = scratch.withUnsafeBytes { raw -> Bool in
      let base = raw.baseAddress!
      return streamUTF8BlockIsInvalidPortable(
        current: base.loadUnaligned(fromByteOffset: 3, as: SIMD16<UInt8>.self),
        previous1: base.loadUnaligned(fromByteOffset: 2, as: SIMD16<UInt8>.self),
        previous2: base.loadUnaligned(fromByteOffset: 1, as: SIMD16<UInt8>.self),
        previous3: base.loadUnaligned(fromByteOffset: 0, as: SIMD16<UInt8>.self))
    }
    let mirroredInvalid = lanes.contains { $0.error != 0 }
    let runValid = bytes.withBase { streamValidateUTF8Inline(base: $0, from: from, to: to) }

    func table(_ name: String, _ indexedBy: String, _ v: SIMD16<UInt8>) -> W.LookupTable {
      W.LookupTable(
        name: name, indexedBy: indexedBy, entries: (0..<16).map { v[$0] },
        bitLabels: Self.utf8ClassNames.map(\.1))
    }
    // A block cut at sixteen bytes can end inside a sequence the next block completes, so the
    // block verdict is only held to the run's when the run fits in the block.
    let comparable = to - from <= 16
    return (
      W.UTF8(
        from: from, length: length,
        tables: [
          table("previous high nibble", "previous >> 4", previousHigh),
          table("previous low nibble", "previous & 0x0F", previousLow),
          table("current high nibble", "current >> 4", currentHigh)
        ], lanes: lanes, valid: runValid),
      blockInvalid == mirroredInvalid && (!comparable || runValid == !mirroredInvalid)
    )
  }

  private static func utf8Role(_ byte: UInt8) -> String {
    switch byte {
    case 0x00...0x7F: return "ascii"
    case 0x80...0xBF: return "continuation"
    case 0xC2...0xDF: return "lead2"
    case 0xE0...0xEF: return "lead3"
    case 0xF0...0xF4: return "lead4"
    default: return "invalid"
    }
  }

  // MARK: - Escapes

  /// One escape, from its backslash. `source` is the escape's bytes as written, which may sit in
  /// two chunks; the decode goes through the shipped table, hex-quad kernel and UTF-8 encoder.
  static func escape(source: [UInt8], fused: Bool) -> (scene: W.Escape, decoded: [UInt8])? {
    guard source.count >= 2, source[0] == 0x5C else { return nil }
    let selector = source[1]

    func quad(at index: Int, role: String) -> W.HexQuad? {
      guard index + 4 <= source.count else { return nil }
      let digits = Array(source[index..<(index + 4)])
      var padded = digits
      padded.append(contentsOf: repeatElement(0x20, count: 16))
      guard let value = padded.withUnsafeBytes({ streamHexQuad(base: $0.baseAddress!, from: 0) })
      else { return nil }
      return W.HexQuad(
        digits: digits, nibbles: (0..<4).map { Int((value >> UInt32(12 - 4 * $0)) & 0xF) },
        value: Int(value), role: role)
    }

    if selector != UInt8(ascii: "u") {
      guard source.count == 2, let decoded = streamDecodeSimpleEscape(selector) else { return nil }
      return (
        W.Escape(
          form: "simple", source: source, selector: selector, tableEntry: decoded, quads: [],
          scalar: nil, decoded: [decoded], decodedText: String(decoding: [decoded], as: UTF8.self),
          fused: fused), [decoded]
      )
    }

    guard let first = quad(at: 2, role: source.count == 12 ? "high surrogate" : "scalar") else {
      return nil
    }
    var scalar = UInt32(first.value)
    var quads = [first]
    var form = "unicode"
    if source.count == 12 {
      guard source[6] == 0x5C, source[7] == UInt8(ascii: "u"),
        let second = quad(at: 8, role: "low surrogate"),
        first.value >= 0xD800, first.value <= 0xDBFF, second.value >= 0xDC00,
        second.value <= 0xDFFF
      else { return nil }
      quads.append(second)
      // The same combination `JSONParser.unicodeEscape` makes.
      scalar = 0x10000 + ((UInt32(first.value) - 0xD800) << 10) + (UInt32(second.value) - 0xDC00)
      form = "surrogatePair"
    } else if source.count != 6 {
      return nil
    }
    let encoded = JSONParser.utf8Word(scalar)
    let decoded = (0..<encoded.count).map { UInt8(truncatingIfNeeded: encoded.word >> UInt64(8 * $0)) }
    return (
      W.Escape(
        form: form, source: source, selector: selector, tableEntry: nil, quads: quads,
        scalar: "U+" + String(scalar, radix: 16, uppercase: true).leftPadded(to: 4),
        decoded: decoded, decodedText: String(decoding: decoded, as: UTF8.self), fused: fused),
      decoded
    )
  }

  // MARK: - Keys

  static func wordBytes(_ word: UInt64) -> [UInt8] {
    (0..<8).map { UInt8(truncatingIfNeeded: word >> UInt64($0 * 8)) }
  }

  static func kindName(_ kind: StreamFieldKind) -> String {
    switch kind {
    case .int: "Int"
    case .double: "Double"
    case .bool: "Bool"
    case .streamString: "StreamString"
    case .container: "object"
    default: String(describing: kind)
    }
  }

  static func keyText(of entry: StreamFieldEntry, in table: StreamFieldTable) -> String {
    String(
      decoding: UnsafeBufferPointer(
        start: table.keyBytes + Int(entry.keyStart), count: Int(entry.keyLength)), as: UTF8.self)
  }

  static func fieldTable(schema: Int, name: String, _ table: StreamFieldTable) -> W.FieldTable {
    W.FieldTable(
      schema: schema, name: name, strategy: table.index != nil ? "indexed" : "scan",
      threshold: StreamFieldTable.indexThreshold,
      entries: (0..<table.count).map { index in
        let entry = table.entries[index]
        return W.FieldEntry(
          index: index, key: Self.keyText(of: entry, in: table),
          wordBytes: Self.wordBytes(entry.keyWord), keyLength: Int(entry.keyLength),
          kind: Self.kindName(entry.kind), offset: Int(entry.offset))
      })
  }

  /// One key resolved against a scanned table: `streamMatchField` stepped out, then the shipped
  /// function run over the same entries. Returns nil for an indexed table, which the walkthrough's
  /// model never builds.
  static func keyMatch(
    _ key: [UInt8], table: StreamFieldTable, tableIndex: Int, inPlace: Bool, shipped: Int
  ) -> (scene: W.KeyMatch, agrees: Bool)? {
    guard table.index == nil else { return nil }
    var steps: [W.KeyMatchStep] = []
    var mirrored: Int32 = -1
    var matcher: Int32 = -1
    var word: UInt64 = 0

    key.withUnsafeBufferPointer { buffer in
      let span = buffer.span
      // An empty key has no base address; the padded word of nothing is zero.
      if let start = buffer.baseAddress {
        word = streamPaddedWord(base: UnsafeRawPointer(start), from: 0, to: buffer.count)
      }
      let length = UInt16(truncatingIfNeeded: buffer.count)
      var index = 0
      while index < table.count {
        let entry = table.entries + index
        let wordEqual = entry.pointee.keyWord == word
        let lengthEqual = entry.pointee.keyLength == length
        var tailChecked = false
        var tailEqual = false
        var hit = false
        if wordEqual && lengthEqual {
          if buffer.count <= 8 {
            hit = true
          } else {
            tailChecked = true
            tailEqual = streamFieldTailMatches(entry, keyBytes: table.keyBytes, span)
            hit = tailEqual
          }
        }
        steps.append(
          W.KeyMatchStep(
            entry: index, wordEqual: wordEqual, lengthEqual: lengthEqual,
            tailChecked: tailChecked, tailEqual: tailEqual, hit: hit))
        if hit {
          mirrored = Int32(index)
          break
        }
        index += 1
      }
      matcher = streamMatchField(table.entries, count: table.count, keyBytes: table.keyBytes, span)
    }

    return (
      W.KeyMatch(
        table: tableIndex, key: String(decoding: key, as: UTF8.self), bytes: key,
        wordBytes: Self.wordBytes(word), length: key.count, inPlace: inPlace, steps: steps,
        matched: Int(mirrored), shipped: shipped),
      mirrored == matcher && Int(mirrored) == shipped
    )
  }

  // MARK: - Numbers

  static func numberScan(_ bytes: KernelBytes, from: Int) -> (scene: W.NumberScan, end: Int, agrees: Bool) {
    let to = bytes.count
    let high = streamNumberClassHighTable
    let low = streamNumberClassLowTable
    let lanes = (0..<16).map { lane -> W.NumberLane in
      let live = from + lane < to
      let byte = bytes[from + lane]
      let hi = high[Int(byte >> 4)]
      let lo = low[Int(byte & 0x0F)]
      return W.NumberLane(
        lane: lane, byte: byte, indices: [Int(byte >> 4), Int(byte & 0x0F)], values: [hi, lo],
        hit: hi & lo != 0, live: live)
    }
    let end = bytes.withBase { streamNumberRunEnd(base: $0, from: from, to: to) }
    // Within the first block, the run ends at the first live lane the two tables miss.
    let firstMiss = lanes.first(where: { !$0.live || !$0.hit })?.lane ?? 16
    let agrees = end - from >= 16 ? firstMiss == 16 : firstMiss == end - from
    let labels = ["digit", "dot", "plus", "dash", "e/E"]
    return (
      W.NumberScan(
        from: from, to: to, end: end,
        tables: [
          W.LookupTable(
            name: "high nibble", indexedBy: "byte >> 4", entries: (0..<16).map { high[$0] },
            bitLabels: labels),
          W.LookupTable(
            name: "low nibble", indexedBy: "byte & 0x0F", entries: (0..<16).map { low[$0] },
            bitLabels: labels)
        ], lanes: lanes, cut: end == to), end, agrees
    )
  }

  /// `emitNumber`'s gate for the eight-digit kernel, spelled as the parser spells it.
  static func takesShortInteger(_ bytes: KernelBytes, from: Int, end: Int) -> Bool {
    end - from <= 8 && end >= 8 && (bytes[from] != UInt8(ascii: "0") || end - from == 1)
  }

  static func shortInteger(_ bytes: KernelBytes, from: Int, end: Int) -> (
    scene: W.ShortInteger, value: UInt64?, agrees: Bool
  ) {
    let digitCount = end - from
    let shipped = bytes.withBase { streamShortInteger(base: $0, from: from, end: end) }
    let word = bytes.withBase {
      UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: end - 8, as: UInt64.self))
    }
    let shift = UInt64(truncatingIfNeeded: 8 * (8 - digitCount))
    let keep = UInt64.max << shift
    let biased = (word & keep) &- (0x3030_3030_3030_3030 & keep)
    let bad = ((biased &+ 0x7676_7676_7676_7676) | biased) & 0x8080_8080_8080_8080
    var v = (biased &* 2561) >> 8
    let stage1 = v
    v = ((v & 0x00FF_00FF_00FF_00FF) &* 6_553_601) >> 16
    let stage2 = v
    v = ((v & 0x0000_FFFF_0000_FFFF) &* 42_949_672_960_001) >> 32
    let mirrored: UInt64? = bad == 0 ? v & 0xFFFF_FFFF : nil

    func step(_ label: String, _ op: String, _ value: UInt64) -> W.SWARStep {
      W.SWARStep(
        label: label, op: op, bytes: Self.wordBytes(value),
        hex: String(value, radix: 16, uppercase: true).leftPadded(to: 16))
    }
    return (
      W.ShortInteger(
        digitCount: digitCount, loadFrom: end - 8,
        steps: [
          step("load", "ldur", word), step("mask", "lsl", keep), step("masked", "and", word & keep),
          step("bias", "sub", biased), step("validate", "tst", bad), step("pairs", "mul · lsr 8", stage1),
          step("quads", "mul · lsr 16", stage2), step("value", "mul · lsr 32", v & 0xFFFF_FFFF)
        ], value: shipped.map(String.init) ?? "nil", fromBuffer: bytes.origin == nil),
      shipped, shipped == mirrored
    )
  }

  static func number(_ info: NumberInfo) -> W.Number {
    W.Number(
      magnitude: String(info.magnitude), exponent: Int(info.exponent),
      digitCount: Int(info.digitCount), negative: info.flags.contains(.negative),
      fraction: info.flags.contains(.fraction), hasExponent: info.flags.contains(.exponent),
      overflowed: info.flags.contains(.overflowed))
  }

  /// `emitGeneralNumber`'s walk: the grammar is the order of the segments, and each digit segment
  /// goes through the shipped `streamAccumulateDigits`.
  static func numberWalk(_ bytes: KernelBytes, from: Int, end: Int) -> (
    scene: W.NumberWalk, info: NumberInfo
  )? {
    var segments: [W.NumberSegment] = []
    var flags = NumberInfo.Flags()
    var magnitude: UInt64 = 0
    var i = from

    func text(_ range: Range<Int>) -> String {
      String(decoding: range.map { bytes[$0] }, as: UTF8.self)
    }
    func push(_ role: String, _ range: Range<Int>) {
      segments.append(
        W.NumberSegment(
          role: role, from: range.lowerBound, length: range.count, text: text(range),
          magnitudeAfter: String(magnitude)))
    }

    if i < end, bytes[i] == UInt8(ascii: "-") {
      flags.insert(.negative)
      push("sign", i..<(i + 1))
      i += 1
    }
    let integerStart = i
    i = bytes.withBase {
      streamAccumulateDigits(base: $0, from: i, to: end, into: &magnitude, oneByteStep: true)
    }
    let integerDigits = i - integerStart
    guard integerDigits > 0 else { return nil }
    push("integer", integerStart..<i)

    var fractionDigits = 0
    if i < end, bytes[i] == UInt8(ascii: ".") {
      flags.insert(.fraction)
      push("point", i..<(i + 1))
      i += 1
      let fractionStart = i
      i = bytes.withBase {
        streamAccumulateDigits(base: $0, from: i, to: end, into: &magnitude)
      }
      fractionDigits = i - fractionStart
      guard fractionDigits > 0 else { return nil }
      push("fraction", fractionStart..<i)
    }

    var explicitExponent: Int32 = 0
    var exponentNegative = false
    if i < end, bytes[i] | 0x20 == UInt8(ascii: "e") {
      flags.insert(.exponent)
      push("exponentMark", i..<(i + 1))
      i += 1
      if i < end, bytes[i] == UInt8(ascii: "-") || bytes[i] == UInt8(ascii: "+") {
        exponentNegative = bytes[i] == UInt8(ascii: "-")
        push("exponentSign", i..<(i + 1))
        i += 1
      }
      let exponentStart = i
      while i < end {
        let digit = bytes[i] &- UInt8(ascii: "0")
        guard digit < 10 else { break }
        if explicitExponent < 10_000 { explicitExponent = explicitExponent &* 10 &+ Int32(digit) }
        i += 1
      }
      guard i > exponentStart else { return nil }
      push("exponent", exponentStart..<i)
    }
    guard i == end else { return nil }

    let totalDigits = integerDigits + fractionDigits
    if totalDigits > 19 { flags.insert(.overflowed) }
    let signed = exponentNegative ? -explicitExponent : explicitExponent
    let info = NumberInfo(
      magnitude: magnitude, exponent: Int16(clamping: Int(signed) - fractionDigits),
      digitCount: UInt16(clamping: totalDigits), flags: flags)
    return (
      W.NumberWalk(
        text: text(from..<end), segments: segments, info: Self.number(info),
        fromBuffer: bytes.origin == nil), info
    )
  }

  // MARK: - Conversion

  static func intConversion(member: String, info: NumberInfo, stored: Int) -> (
    scene: W.Conversion, agrees: Bool
  ) {
    let exact = streamParseIntExact(info)
    return (
      W.Conversion(
        member: member, tier: "int", info: Self.number(info), stored: String(stored),
        storedBits: nil, exact: nil, eiselLemire: nil), exact == stored
    )
  }

  /// The `Double` tiers in the order the sink asks them: Clinger's exact path, then Eisel-Lemire.
  /// Returns nil when neither answers (the `String` fallback), which the walkthrough's document
  /// does not reach.
  static func doubleConversion(member: String, info: NumberInfo, stored: Double) -> (
    scene: W.Conversion, agrees: Bool
  )? {
    let bits = traceHex(stored.bitPattern, width: 16)
    let negative = info.flags.contains(.negative)
    let exponent = Int(info.exponent)

    if let exact = streamParseDoubleExact(info) {
      let index = abs(exponent)
      return (
        W.Conversion(
          member: member, tier: "exact", info: Self.number(info), stored: "\(stored)",
          storedBits: bits,
          exact: W.Exact(
            significand: (negative ? "-" : "") + String(info.magnitude), power: index,
            scale: exponent == 0 ? "1" : "\(streamExactPow10(index))", divides: exponent < 0),
          eiselLemire: nil), exact.bitPattern == stored.bitPattern
      )
    }

    guard !info.flags.contains(.overflowed), info.magnitude != 0,
      exponent >= streamPow10MinExponent, exponent <= streamPow10MaxExponent,
      let shipped = streamEiselLemire(
        magnitude: info.magnitude, exponent: exponent, negative: negative, as: Double.self)
    else { return nil }

    // `streamEiselLemire` for `Double`, with each intermediate kept. The table row and the product
    // come from the shipped table and the shipped `streamPow10Product`.
    let mantissaBits = Double.significandBitCount
    let leadingZeros = info.magnitude.leadingZeroBitCount
    let normalized = info.magnitude << UInt64(leadingZeros)
    let tableIndex = 2 * (exponent - streamPow10MinExponent)
    let table = stream_parsing_pow10_128().unsafelyUnwrapped
    let precisionMask = UInt64.max >> UInt64(mantissaBits + 3)
    let first = normalized.multipliedFullWidth(by: table[tableIndex])
    let product = streamPow10Product(exponent, normalized, precisionMask: precisionMask)
    let secondMultiply = first.high & precisionMask == precisionMask
    let upperBit = Int(product.high >> 63)
    let shift = upperBit + (64 - mantissaBits - 3)
    let wide = product.high >> UInt64(shift)
    var mantissa = wide
    mantissa &+= mantissa & 1
    mantissa >>= 1
    let rounded = mantissa
    var power2 = streamPowerOfTwoExponent(exponent) + upperBit - leadingZeros - Double.streamMinExponent
    var carried = false
    if mantissa >= (1 << UInt64(mantissaBits + 1)) {
      mantissa >>= 1
      power2 += 1
      carried = true
    }
    mantissa &= ~(1 << UInt64(mantissaBits))
    let assembled =
      (negative ? UInt64(1) << 63 : 0) | (UInt64(power2) << UInt64(mantissaBits)) | mantissa

    func hex(_ value: UInt64) -> String { traceHex(value, width: 16) }
    return (
      W.Conversion(
        member: member, tier: "eiselLemire", info: Self.number(info), stored: "\(stored)",
        storedBits: bits, exact: nil,
        eiselLemire: W.EiselLemire(
          magnitude: String(info.magnitude), exponent: exponent, leadingZeros: leadingZeros,
          normalized: hex(normalized), tableIndex: tableIndex, tableHigh: hex(table[tableIndex]),
          tableLow: hex(table[tableIndex + 1]), firstHigh: hex(first.high),
          firstLow: hex(first.low), precisionMask: hex(precisionMask),
          secondMultiply: secondMultiply, productHigh: hex(product.high),
          productLow: hex(product.low), upperBit: upperBit, shift: shift, mantissaWide: hex(wide),
          roundBit: Int(wide & 1), mantissaRounded: hex(rounded), carried: carried, power2: power2,
          biasedExponent: power2, mantissa: hex(mantissa), sign: negative ? 1 : 0,
          bits: hex(assembled), value: "\(Double(bitPattern: assembled))")),
      assembled == shipped.bitPattern && shipped.bitPattern == stored.bitPattern
    )
  }

  // MARK: - Literals

  static let literals: [(text: String, word: UInt32, wordAt: Int)] = [
    ("true", 0x6575_7274, 0), ("false", 0x6573_6c61, 1), ("null", 0x6c6c_756e, 0)
  ]

  // MARK: - Skipped subtrees

  /// Walks a skipped subtree the way `consumeSkipRun` does, with the same `package` scanners in
  /// the same order, then runs `consumeSkipRun` itself from the same state over the same bytes.
  /// `from` is the first byte inside the refused container.
  static func skip(
    _ bytes: KernelBytes, key: String, from: Int, startDepth: Int, containers seed: UInt64
  ) throws -> (scene: W.Skip, end: Int, completed: Bool, agrees: Bool) {
    var steps: [W.SkipStep] = []
    var end = from
    var completed = false
    let to = bytes.count

    bytes.withBase { base in
      var i = from
      var depth = startDepth
      var containers = seed
      let endDepth = startDepth - 1

      while i < to {
        let scanned = streamWhitespaceEndByte(base: base, from: i, to: to)
        i = scanned.end
        if i == to { break }
        let byte = scanned.byte
        let at = i
        let before = depth
        i &+= 1
        var action = "literal"
        var scanner: String?

        switch byte {
        case UInt8(ascii: "{"):
          containers |= 1 << UInt64(depth)
          depth &+= 1
          action = "open"
        case UInt8(ascii: "["):
          containers &= ~(1 << UInt64(depth))
          depth &+= 1
          action = "open"
        case UInt8(ascii: "}"), UInt8(ascii: "]"):
          action = "close"
          if depth &- 1 == endDepth {
            depth &-= 1
            steps.append(
              W.SkipStep(
                offset: at, byte: byte, action: "done", scanner: nil, next: i, depthBefore: before,
                depthAfter: depth, emits: true))
            end = i
            completed = true
            return
          }
          depth &-= 1
        case UInt8(ascii: "\""):
          action = "string"
          scanner = "streamStringRun"
          var j = i
          while j < to {
            let run = streamStringRun(base: base, from: j, to: to)
            j = run.end
            guard j < to else { break }
            let terminator = base.load(fromByteOffset: j, as: UInt8.self)
            j &+= 1
            if terminator == UInt8(ascii: "\"") { break }
            if terminator == UInt8(ascii: "\\") { j &+= 1 }
          }
          i = j
        case UInt8(ascii: ","), UInt8(ascii: ":"): action = "separator"
        case UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "+"), UInt8(ascii: "E"),
          UInt8(ascii: "0")...UInt8(ascii: "9"):
          action = "number"
          scanner = "streamNumberRunEnd"
          i = streamNumberRunEnd(base: base, from: at, to: to)
        default: break
        }

        steps.append(
          W.SkipStep(
            offset: at, byte: byte, action: action, scanner: scanner, next: i, depthBefore: before,
            depthAfter: depth, emits: false))
      }
      if !completed { end = i }
    }

    var parser = JSONParser()
    parser.state = .skipping
    parser.depth = startDepth
    parser.containers = seed
    parser.skipEndDepth = UInt8(startDepth - 1)
    var sink = CountingSink()
    let storage = UnsafeMutableRawBufferPointer.allocate(byteCount: bytes.storage.count, alignment: 16)
    defer { storage.deallocate() }
    storage.copyBytes(from: bytes.storage)
    let shippedEnd = try parser.consumeSkipRun(
      base: UnsafeRawPointer(storage.baseAddress!), from: from, to: to, into: &sink)

    return (
      W.Skip(key: key, from: from, end: end, startDepth: startDepth, steps: steps), end, completed,
      end == shippedEnd && sink.closes == (completed ? 1 : 0) && sink.others == 0
    )
  }
}

/// Counts what a skipped subtree delivers: exactly one close, and nothing else.
struct CountingSink: StreamParseSink {
  var closes = 0
  var others = 0
  var streamFailure: StreamSinkFailure?

  mutating func beginObject() -> StreamContainerDisposition {
    self.others += 1
    return .stream
  }
  mutating func endObject() { self.closes += 1 }
  mutating func beginArray() -> StreamContainerDisposition {
    self.others += 1
    return .stream
  }
  mutating func endArray() { self.closes += 1 }
  mutating func key(_ bytes: Span<UInt8>) { self.others += 1 }
  mutating func string(_ bytes: Span<UInt8>) { self.others += 1 }
  mutating func stringBegin() { self.others += 1 }
  mutating func stringChunk(_ bytes: Span<UInt8>) { self.others += 1 }
  mutating func stringEnd() { self.others += 1 }
  mutating func number(_ bytes: Span<UInt8>, info: NumberInfo) { self.others += 1 }
  mutating func boolean(_ value: Bool) { self.others += 1 }
  mutating func null() { self.others += 1 }
}

extension String {
  func leftPadded(to width: Int) -> String {
    String(repeating: "0", count: max(0, width - self.count)) + self
  }
}
