import Testing

@testable import StreamParsingCore

// `JSONParser` is 64 bytes with no padding left; adding a field silently spills past a cache line
// and shifts the sink in `PartialsStream`.
@Suite("JSONParser layout tests")
struct JSONParserLayoutTests {
  @Test("Parser Is Sixty Four Bytes")
  func parserIsSixtyFourBytes() {
    #expect(MemoryLayout<JSONParser>.size == 64)
    #expect(MemoryLayout<JSONParser>.stride == 64)
  }
}
