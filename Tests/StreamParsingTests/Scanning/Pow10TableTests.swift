import Testing

@testable import StreamParsingCore

@Suite
struct `Pow 10 table tests` {
  // The table is generated C, so what matters is each entry's bit pattern, not its approximation.
  // The standard library's parser is the oracle because it is independent of how the table was
  // emitted.
  @Test
  func `Every Entry Is The Correctly Rounded Power Of Ten`() {
    for exponent in 0...22 {
      let expected = Double("1e\(exponent)")!
      let actual = streamExactPow10(exponent)
      #expect(actual.bitPattern == expected.bitPattern, "10^\(exponent)")
    }
  }

  // The callers bound the index against this count rather than being handed an optional.
  @Test
  func `The Table Stops At The Last Exact Power Of Ten`() {
    #expect(streamExactPow10Count == 23)
  }
}
