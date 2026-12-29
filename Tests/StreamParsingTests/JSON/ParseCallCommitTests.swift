import CustomDump
import Testing

import StreamParsingCore

// `parse(byte:)` delivers string bytes from a scratch buffer overwritten on the next byte, so
// `commit()` must flush before returning.
@Suite
struct `Parse call commit tests` {
  private struct DeferringLog: StreamParseSink {
    var log: [String] = []
    var committedText: [UInt8] = []
    private var deferred: [UnsafeRawBufferPointer] = []

    mutating func beginObject() -> StreamContainerDisposition {
      self.log.append("{")
      return .stream
    }
    mutating func endObject() { self.log.append("}") }
    mutating func beginArray() -> StreamContainerDisposition {
      self.log.append("[")
      return .stream
    }
    mutating func endArray() { self.log.append("]") }
    mutating func key(_ bytes: Span<UInt8>) { self.log.append("key") }
    mutating func stringBegin() { self.log.append("str(") }
    mutating func stringChunk(_ bytes: Span<UInt8>) {
      self.log.append("chunk")
      self.deferred.append(bytes.withUnsafeBytes { $0 })
    }
    mutating func stringEnd() { self.log.append("str)") }
    mutating func number(_ bytes: Span<UInt8>, info: NumberInfo) { self.log.append("num") }
    mutating func boolean(_ value: Bool) { self.log.append("bool") }
    mutating func null() { self.log.append("null") }

    mutating func commit() {
      for region in self.deferred { self.committedText.append(contentsOf: region) }
      self.deferred.removeAll()
      self.log.append("commit")
    }

    var streamFailure: StreamSinkFailure? { nil }
  }

  @Test
  func `Every byte-fed call that delivers ends with a commit`() throws {
    let document = Array(#"{"k":"hello, byte-fed world","n":[1,true]}"#.utf8)
    var parser = JSONParser()
    var sink = DeferringLog()
    for (offset, byte) in document.enumerated() {
      let before = sink.log.count
      try parser.parse(byte: byte, into: &sink)
      let delivered = sink.log[before...].contains { $0 != "commit" }
      if delivered {
        #expect(sink.log.last == "commit", "byte \(offset) delivered without a commit")
      }
    }
    try parser.finish(into: &sink)
    expectNoDifference(String(decoding: sink.committedText, as: UTF8.self), "hello, byte-fed world")
  }
}
