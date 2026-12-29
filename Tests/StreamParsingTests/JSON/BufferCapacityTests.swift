import CustomDump
import Testing

import StreamParsing
import StreamParsingCore

// The parser's buffer holds one token at a time, so `bufferCapacity` limits the length of a token,
// not of the document. A token that fits inside one chunk is emitted from the input directly and
// never reaches the buffer, so every case here has to be fed in pieces to mean anything.
@Suite
struct `Buffer capacity tests` {
  private static func parse(_ json: String, capacity: Int, chunk: Int) throws {
    var sink = CountingConformanceSink()
    try feed(Array(json.utf8), chunk: chunk, into: &sink, bufferCapacity: capacity)
  }

  private static func failure(_ json: String, capacity: Int, chunk: Int) -> JSONParsingError? {
    do {
      try Self.parse(json, capacity: capacity, chunk: chunk)
      return nil
    } catch let error as JSONParsingError {
      return error
    } catch {
      return nil
    }
  }

  @Test(arguments: [0, 1, 16, 63])
  func `Capacity is floored at sixty four bytes`(capacity: Int) throws {
    let key = String(repeating: "k", count: 48)
    try Self.parse("{\"\(key)\":1}", capacity: capacity, chunk: 1)
  }

  @Test(arguments: [64, 256, 4_096])
  func `A token shorter than capacity parses byte by byte`(capacity: Int) throws {
    let key = String(repeating: "k", count: capacity - 16)
    try Self.parse("{\"\(key)\":1}", capacity: capacity, chunk: 1)
  }

  // A key longer than capacity is pinned by `Exhaustion does not depend on chunking` below.
  @Test
  func `A number longer than capacity is rejected`() {
    let number = String(repeating: "9", count: 4_096)
    expectNoDifference(Self.failure("[\(number)]", capacity: 64, chunk: 1)?.reason, .bufferExhausted)
  }

  // Only keys and numbers have to arrive whole. A string is emitted as chunks, so it drains the
  // buffer as it fills it.
  @Test(arguments: [1, 7, 64])
  func `A string is not bounded by capacity`(chunk: Int) throws {
    let plain = String(repeating: "a", count: 16_384)
    try Self.parse("[\"\(plain)\"]", capacity: 64, chunk: chunk)

    let escaped = String(repeating: #"\n"#, count: 8_192)
    try Self.parse("[\"\(escaped)\"]", capacity: 64, chunk: chunk)
  }

  // Draining the buffer as it fills is only safe if the content still comes out whole and in order.
  @Test(arguments: [1, 7, 64])
  func `A string longer than capacity decodes intact`(chunk: Int) throws {
    let body = String(repeating: #"escaped\n\"body\" "#, count: 512)
    let expected = String(repeating: "escaped\n\"body\" ", count: 512)
    let json = Array(#"{"title":"t","body":"\#(body)"}"#.utf8)

    var stream = PartialsStream(initialValue: CapacityDocument.Partial(), from: .json(bufferCapacity: 64))
    var index = 0
    while index < json.count {
      let end = Swift.min(index + chunk, json.count)
      try stream.next(json[index..<end])
      index = end
    }
    let document = try stream.finish()
    expectNoDifference(document.body.map { String($0) }, expected as String?)
  }

  @Test(arguments: [1, 3, 7, 64])
  func `Exhaustion does not depend on chunking`(chunk: Int) {
    let key = String(repeating: "k", count: 512)
    expectNoDifference(Self.failure("{\"\(key)\":1}", capacity: 64, chunk: chunk)?.reason, .bufferExhausted)
  }

  @Test
  func `The stream format carries capacity to the parser`() throws {
    let key = String(repeating: "k", count: 512)
    let json = Array("{\"\(key)\":1}".utf8)

    var wide = PartialsStream(initialValue: CapacityCounts.Partial(), from: .json(bufferCapacity: 4_096))
    for byte in json { try wide.next(byte) }
    _ = try wide.finish()

    var narrow = PartialsStream(initialValue: CapacityCounts.Partial(), from: .json(bufferCapacity: 64))
    #expect(throws: JSONParsingError.self) {
      for byte in json { try narrow.next(byte) }
      _ = try narrow.finishAndReset()
    }
  }
}

@StreamParseable
private struct CapacityCounts: Equatable {
  var counts: [String: Int] = [:]
}

@StreamParseable
private struct CapacityDocument: Equatable {
  var title: String = ""
  var body: String = ""
}
