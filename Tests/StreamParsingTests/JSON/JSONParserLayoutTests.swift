import Testing

@testable import StreamParsingCore

// `JSONParser` is exactly 64 bytes with no padding left. A new stored property compiles fine and
// silently grows it past a 64-byte line, shifting the sink that follows it in `PartialsStream`, so
// adding a field is a layout decision to measure.
@Suite("JSONParser layout tests")
struct JSONParserLayoutTests {
  @Test("Parser Is Sixty Four Bytes")
  func parserIsSixtyFourBytes() {
    #expect(MemoryLayout<JSONParser>.size == 64)
    #expect(MemoryLayout<JSONParser>.stride == 64)
  }
}
