import Testing

import StreamParsing
import StreamParsingCore

// Numbers whose token begins near the start of the buffer, where a kernel that reads *backwards*
// from the token's end can run off the front of it. That defect shipped past a green suite: the
// kernels' unit tests padded the token with a prefix long enough to make the read legal, and the
// parser level tests read out of bounds into memory that happened to be mapped.
//
// So the property is not "the kernel computes the right value" but "a number at *every* offset a
// document can put one at still parses", driven through the real parser, in bulk and byte fed.
//
// **Run this suite with `swift test --sanitize=address`, or it proves nothing.** The out of bounds
// bytes are masked away before they can reach the result, so with the `to >= 8` bound deleted from
// the short integer kernel's call site a plain `swift test` stays green.

@Suite
struct `Number buffer bounds tests` {
  private static func parse(_ text: String) throws -> [UInt64] {
    var sink = BoundsRecordingSink()
    try feed(Array(text.utf8), into: &sink)
    return sink.magnitudes
  }

  @Test
  func `A decimal at every offset from the start of a document parses`() throws {
    for padding in 0...24 {
      let key = String(repeating: "a", count: padding)
      let document = padding == 0 ? "[1.5,2.25,300.125]" : "{\"\(key)\":[1.5,2.25,300.125]}"
      #expect(try Self.parse(document) == [15, 225, 300_125], "at padding \(padding)")
    }
  }

  @Test
  func `A bare decimal document parses at the very start of the buffer`() throws {
    #expect(try Self.parse("1.5") == [15])
    #expect(try Self.parse("[0.5]") == [5])
    #expect(try Self.parse("[1]") == [1])
    #expect(try Self.parse("[1.25,3]") == [125, 3])
  }

  // Fed one byte at a time, so every token is reassembled in the parser's own buffer, where the
  // short-integer kernel's eight byte backward read has a different origin again.
  @Test
  func `Byte fed decimals agree with bulk`() throws {
    for document in ["[1.5]", "[0.5,1.25]", "{\"a\":12.345,\"b\":6}", "[1234.5678]"] {
      var bulkParser = JSONParser()
      var bulk = BoundsRecordingSink()
      try Array(document.utf8).withUnsafeBufferPointer { try bulkParser.parse($0, into: &bulk) }
      try bulkParser.finish(into: &bulk)

      var byteParser = JSONParser()
      var byteFed = BoundsRecordingSink()
      for byte in Array(document.utf8) { try byteParser.parse(byte: byte, into: &byteFed) }
      try byteParser.finish(into: &byteFed)

      #expect(bulk.magnitudes == byteFed.magnitudes, "on \(document)")
    }
  }
}

private struct BoundsRecordingSink: StreamParseSink {
  var streamFailure: StreamSinkFailure?
  var magnitudes: [UInt64] = []

  mutating func beginObject() -> StreamContainerDisposition { .stream }
  mutating func endObject() {}
  mutating func beginArray() -> StreamContainerDisposition { .stream }
  mutating func endArray() {}
  mutating func key(_ bytes: Span<UInt8>) {}
  mutating func stringBegin() {}
  mutating func stringChunk(_ bytes: Span<UInt8>) {}
  mutating func stringEnd() {}
  mutating func number(_ bytes: Span<UInt8>, info: NumberInfo) {
    self.magnitudes.append(info.magnitude)
  }
  mutating func boolean(_ value: Bool) {}
  mutating func null() {}
}
