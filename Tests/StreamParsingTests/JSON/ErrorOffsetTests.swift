import CustomDump
import Testing

import StreamParsing
import StreamParsingCore

// Pins two bugs: `error()` reporting chunk-local offsets and `finish` double-counting sink failures.
@Suite
struct `Error offset tests` {
  private static func parse(_ bytes: [UInt8], splitAt: Int) throws {
    var sink = CountingConformanceSink()
    try feed(bytes, splitAt: splitAt, into: &sink)
  }

  private static func failure(_ bytes: [UInt8], splitAt: Int) -> JSONParsingError? {
    do {
      try Self.parse(bytes, splitAt: splitAt)
      return nil
    } catch let error as JSONParsingError {
      return error
    } catch {
      return nil
    }
  }

  private static func bytewiseFailure(_ bytes: [UInt8]) -> JSONParsingError? {
    var sink = CountingConformanceSink()
    do {
      try feedByByte(bytes, into: &sink)
      return nil
    } catch {
      return error
    }
  }

  // MARK: - The offset does not depend on feed granularity

  @Test(arguments: [
    "[1, x]",
    #"{"a":}"#,
    "[txue]",
    "[trxe]",
    "[trux]",
    "[fxlse]",
    "[faxse]",
    "[falxe]",
    "[falsx]",
    "[nxll]",
    "[nuxl]",
    "[nulx]",
    "[--1]",
    "[1e--2]",
    "[1.2.3]",
    "[01]",
    #"{"a" 1}"#,
    #"{"a"1}"#,
    #""ab\q""#,
    "\"a\u{5C}uD800\u{5C}uD801\"",
    "[1,]",
    "[1]]",
  ])
  func `Reports the same offset at every split`(json: String) {
    let bytes = Array(json.utf8)
    guard let expected = Self.failure(bytes, splitAt: bytes.count) else {
      Issue.record("Expected the bulk parse of \(json) to fail.")
      return
    }
    for split in 0...bytes.count {
      let actual = Self.failure(bytes, splitAt: split)
      expectNoDifference(actual, expected, "\(json) split at \(split)")
    }
    expectNoDifference(Self.bytewiseFailure(bytes), expected, "\(json) byte by byte")
  }

  @Test
  func `Reports invalid UTF-8 at the sequence lead at every split`() {
    let bytes: [UInt8] = Array(#"["ab"#.utf8) + [0xE0, 0x80, 0x80] + Array(#""]"#.utf8)
    guard let expected = Self.failure(bytes, splitAt: bytes.count) else {
      Issue.record("Expected the overlong sequence to be rejected.")
      return
    }
    expectNoDifference(expected.byteOffset, 4)
    for split in 0...bytes.count {
      expectNoDifference(Self.failure(bytes, splitAt: split), expected, "split at \(split)")
    }
    expectNoDifference(Self.bytewiseFailure(bytes), expected, "byte by byte")
  }

  // MARK: - The offset names the right byte

  @Test(arguments: [
    ("[1, x]", JSONParsingError.Reason.unexpectedToken, 4),
    (#"{"a" 1}"#, .unexpectedToken, 5),
    ("[trux]", .invalidLiteral, 4),
    ("[--1]", .invalidNumber, 4),
    ("[1e--2]", .invalidNumber, 6),
    ("[01]", .invalidNumber, 3),
    (#""ab\q""#, .invalidEscape, 4),
    (#"{"a":1}}"#, .trailingContent, 7),
    ("[1,]", .unexpectedToken, 3),
  ])
  func `Reports the detection byte in a bulk parse`(
    json: String, reason: JSONParsingError.Reason, offset: Int
  ) {
    let bytes = Array(json.utf8)
    let error = Self.failure(bytes, splitAt: bytes.count)
    expectNoDifference(error, JSONParsingError(reason: reason, byteOffset: offset), "\(json)")
  }
  // Pins a bug where a finished root scalar (`.afterValue` at depth 0) reported trailing content as
  // `unexpectedToken`.
  @Test(arguments: [
    ("1 2", 2), ("1,", 1), ("1]", 1), ("1}", 1), (#""a" "b""#, 4), ("true false", 5),
    ("null}", 4), ("true]", 4), (#""value"]"#, 7), ("-1.5e3 [", 7), ("1" + String(repeating: " ", count: 80) + "2", 81),
  ])
  func `A root scalar's trailing bytes report trailing content`(json: String, offset: Int) {
    let bytes = Array(json.utf8)
    let expected = JSONParsingError(reason: .trailingContent, byteOffset: offset)
    for split in 0...bytes.count {
      expectNoDifference(Self.failure(bytes, splitAt: split), expected, "\(json) split at \(split)")
    }
    expectNoDifference(Self.bytewiseFailure(bytes), expected, "\(json) byte by byte")
  }

  @Test(arguments: [("[1 2]", 3), ("[1}", 2), (#"{"a":1]"#, 6), ("[[1],}", 5)])
  func `A nested value's stray bytes stay unexpected tokens`(json: String, offset: Int) {
    let bytes = Array(json.utf8)
    let expected = JSONParsingError(reason: .unexpectedToken, byteOffset: offset)
    expectNoDifference(Self.failure(bytes, splitAt: bytes.count), expected, "\(json)")
    expectNoDifference(Self.bytewiseFailure(bytes), expected, "\(json) byte by byte")
  }


  @Test
  func `Reports end of input for errors finish detects`() {
    let bytes = Array(#"{"a":1"#.utf8)
    let error = Self.failure(bytes, splitAt: bytes.count)
    expectNoDifference(error, JSONParsingError(reason: .unterminatedContainer, byteOffset: 6))
  }

  @Test
  func `Reports depth exceeded at the bracket that crossed the limit`() {
    let bytes = [UInt8](repeating: UInt8(ascii: "["), count: 70)
    let error = Self.failure(bytes, splitAt: bytes.count)
    expectNoDifference(error, JSONParsingError(reason: .depthExceeded, byteOffset: 64))
  }

  // MARK: - Sink rejections

  // Pins a bug where `fuseAfterValue` consumed the comma and next byte before `checkEmission`,
  // shifting the reported offset.
  private static func sinkFailure<S: StreamParseSink>(
    _ json: String, sink: consuming S, splitAt: Int
  ) -> JSONParsingError? {
    var parser = JSONParser()
    var sink = sink
    let bytes = Array(json.utf8)
    do {
      try bytes.withUnsafeBufferPointer { buffer in
        let first = UnsafeBufferPointer(start: buffer.baseAddress, count: splitAt)
        let second = UnsafeBufferPointer(
          start: buffer.baseAddress! + splitAt, count: buffer.count - splitAt
        )
        if !first.isEmpty { try parser.parse(first, into: &sink) }
        if !second.isEmpty { try parser.parse(second, into: &sink) }
      }
      try parser.finish(into: &sink)
      return nil
    } catch let error as JSONParsingError {
      return error
    } catch {
      return nil
    }
  }

  private static func bytewiseSinkFailure<S: StreamParseSink>(
    _ json: String, sink: consuming S
  ) -> JSONParsingError? {
    var parser = JSONParser()
    var sink = sink
    do {
      for byte in Array(json.utf8) { try parser.parse(byte: byte, into: &sink) }
      try parser.finish(into: &sink)
      return nil
    } catch let error as JSONParsingError {
      return error
    } catch {
      return nil
    }
  }

  @Test(arguments: 0...5)
  func `Reports a rejected number at its own token, not the next`(splitAt: Int) {
    let error = Self.sinkFailure("[1,2]", sink: RejectingSink(rejecting: .number), splitAt: splitAt)
    expectNoDifference(error?.reason, .sinkRejectedToken(StreamSinkFailure(reason: .typeMismatch)))
    expectNoDifference(error?.byteOffset, 2, "split at \(splitAt)")
  }

  @Test(arguments: 0...9)
  func `Reports a rejected string at its own token, not the next`(splitAt: Int) {
    let error = Self.sinkFailure(
      #"["a","b"]"#, sink: RejectingSink(rejecting: .string), splitAt: splitAt
    )
    expectNoDifference(error?.reason, .sinkRejectedToken(StreamSinkFailure(reason: .typeMismatch)))
    expectNoDifference(error?.byteOffset, 2, "split at \(splitAt)")
  }

  @Test(arguments: 0...9)
  func `Reports a rejected key at its own token, not past the colon`(splitAt: Int) {
    let error = Self.sinkFailure(
      #"{"a":"b"}"#, sink: RejectingSink(rejecting: .key), splitAt: splitAt
    )
    expectNoDifference(error?.reason, .sinkRejectedToken(StreamSinkFailure(reason: .typeMismatch)))
    expectNoDifference(error?.byteOffset, 4, "split at \(splitAt)")
  }

  @Test(arguments: 0...12)
  func `Reports a rejected key before the whitespace around its colon`(splitAt: Int) {
    let error = Self.sinkFailure(
      #"{"a"  :  "b"}"#, sink: RejectingSink(rejecting: .key), splitAt: splitAt
    )
    expectNoDifference(error?.reason, .sinkRejectedToken(StreamSinkFailure(reason: .typeMismatch)))
    expectNoDifference(error?.byteOffset, 4, "split at \(splitAt)")
  }

  @Test
  func `Stops before the value when the key is rejected`() {
    var parser = JSONParser()
    var sink = RejectingSink(rejecting: .key)
    let bytes = Array(#"{"a":"b"}"#.utf8)
    _ = try? bytes.withUnsafeBufferPointer { try parser.parse($0, into: &sink) }
    expectNoDifference(sink.startedStrings, 0)
  }

  // MARK: - Fused `\u` escapes

  // Pins a bug where `fusedUnicodeEscapeEnd` reported the first hex digit instead of after the
  // escape.
  @Test(arguments: [
    (Self.simpleEscape, 8),
    (Self.pairEscape, 14),
  ])
  func `Reports a rejected unicode escape after the escape, not at its first hex digit`(
    json: String, offset: Int
  ) {
    let rejection = StreamSinkFailure(reason: .typeMismatch)

    let bytewise = Self.bytewiseSinkFailure(json, sink: RejectingSink(rejecting: .stringChunk))
    expectNoDifference(bytewise?.reason, .sinkRejectedToken(rejection))
    expectNoDifference(bytewise?.byteOffset, offset, "byte by byte")

    for split in 3...7 {
      let cut = Self.sinkFailure(json, sink: RejectingSink(rejecting: .stringChunk), splitAt: split)
      expectNoDifference(cut, bytewise, "bulk split at \(split)")
    }
  }

  // Bulk `coalescedEscapedStringTail` flushes at the closing quote, so rejection reports there.
  @Test(arguments: [
    (Self.simpleEscape, 9),
    (Self.pairEscape, 15),
  ])
  func `Reports a rejected coalesced escape chunk at the value's end`(json: String, offset: Int) {
    let error = Self.sinkFailure(
      json, sink: RejectingSink(rejecting: .stringChunk), splitAt: Array(json.utf8).count
    )
    expectNoDifference(error?.reason, .sinkRejectedToken(StreamSinkFailure(reason: .typeMismatch)))
    expectNoDifference(error?.byteOffset, offset)
  }

  @Test(arguments: ["\u{5C}n", "\u{5C}u0042"])
  func `Reports a rejected coalescing flush at the escape's backslash`(escape: String) {
    let json = "[\"\u{5C}u0041" + String(repeating: "b", count: 63) + escape + "x\"]"
    var parser = JSONParser(bufferCapacity: 64)
    var sink = RejectingSink(rejecting: .stringChunk)
    let bytes = Array(json.utf8)
    var error: JSONParsingError?
    do {
      try bytes.withUnsafeBufferPointer { try parser.parse($0, into: &sink) }
    } catch let caught as JSONParsingError {
      error = caught
    } catch {}
    expectNoDifference(error?.reason, .sinkRejectedToken(StreamSinkFailure(reason: .typeMismatch)))
    expectNoDifference(error?.byteOffset, 71)
  }

  private static let simpleEscape = "[\"\u{5C}u0041x\"]"
  private static let pairEscape = "[\"\u{5C}uD83D\u{5C}uDE00x\"]"

  @Test
  func `Delivers no further tokens after a rejection`() {
    var parser = JSONParser()
    var sink = RejectingSink(rejecting: .string)
    let bytes = Array(#"["a","b"]"#.utf8)
    _ = try? bytes.withUnsafeBufferPointer { try parser.parse($0, into: &sink) }
    expectNoDifference(sink.startedStrings, 1)
  }
}

private struct RejectingSink: StreamParseSink {
  enum Kind { case number, string, key, stringChunk }

  let rejecting: Kind
  var streamFailure: StreamSinkFailure?
  var startedStrings = 0

  init(rejecting: Kind) {
    self.rejecting = rejecting
  }

  private mutating func fail() {
    if self.streamFailure == nil {
      self.streamFailure = StreamSinkFailure(reason: .typeMismatch)
    }
  }

  mutating func beginObject() -> StreamContainerDisposition { .stream }
  mutating func endObject() {}
  mutating func beginArray() -> StreamContainerDisposition { .stream }
  mutating func endArray() {}
  mutating func key(_ bytes: Span<UInt8>) { if self.rejecting == .key { self.fail() } }
  mutating func stringBegin() {
    self.startedStrings &+= 1
    if self.rejecting == .string { self.fail() }
  }
  mutating func stringChunk(_ bytes: Span<UInt8>) {
    if self.rejecting == .stringChunk { self.fail() }
  }
  mutating func stringEnd() {}
  mutating func number(_ bytes: Span<UInt8>, info: NumberInfo) {
    if self.rejecting == .number { self.fail() }
  }
  mutating func boolean(_ value: Bool) {}
  mutating func null() {}
}
