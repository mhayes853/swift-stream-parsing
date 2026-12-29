import Testing

@testable import StreamParsingCore

@Suite
struct `Pow 10 table tests` {
  @Test
  func `Every Entry Is The Correctly Rounded Power Of Ten`() {
    for exponent in 0...22 {
      let expected = Double("1e\(exponent)")!
      let actual = streamExactPow10(exponent)
      #expect(actual.bitPattern == expected.bitPattern, "10^\(exponent)")
    }
  }

  @Test
  func `The Table Stops At The Last Exact Power Of Ten`() {
    #expect(streamExactPow10Count == 23)
  }
}
