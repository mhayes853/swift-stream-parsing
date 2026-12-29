import Testing

@testable import StreamParsingCore

@Suite
struct `Float conversion differential tests` {
  // Parsed once and shared; `Result` preserves parse errors rather than reporting a missing corpus.
  private static let canada: Result<DifferentialSink<Float>?, any Error> = Result {
    guard let bytes = streamBenchmarkCorpus("canada.json") else { return nil }
    return try differentialCheck(bytes, chunk: .max, as: Float.self, tracksKernel: true)
  }

  @Test(arguments: ["canada.json", "mesh.json"])
  func `Every number in a float corpus converts exactly as Float(String) does`(
    name: String
  ) throws {
    let sink: DifferentialSink<Float>
    if name == "canada.json" {
      sink = try #require(try Self.canada.get())
    } else {
      let bytes = try #require(streamBenchmarkCorpus(name))
      sink = try differentialCheck(bytes, chunk: .max, as: Float.self)
    }
    #expect(sink.mismatches.isEmpty, "\(name): \(sink.mismatches)")
    #expect(sink.count > 1000)
    #expect(sink.nilCount == 0)
  }

  @Test
  func `A chunked float corpus converts identically for Float`() throws {
    let bytes = try #require(streamBenchmarkCorpus("canada.json"))
    let sink = try differentialCheck(bytes, chunk: 4093, as: Float.self)
    #expect(sink.mismatches.isEmpty, "\(sink.mismatches)")
    #expect(sink.nilCount == 0)
  }

  @Test
  func `Float reaches the Eisel-Lemire kernel rather than the string fallback`() throws {
    let sink = try #require(try Self.canada.get())
    #expect(sink.beyondExactCount > sink.count / 2)
    let declined = sink.beyondExactCount - sink.kernelCount
    #expect(
      declined * 100 < sink.beyondExactCount,
      "kernel declined \(declined) of \(sink.beyondExactCount)"
    )
  }

  // Excludes exact halfway values like `16777217`, which Eisel-Lemire intentionally declines for
  // round-to-even.
  @Test(
    arguments: [
      "3.14159265358979", "1.7014118e38", "2.5e-30", "1.23456789e-20",
      "7.038531e-26",  // the classic decimal -> Double -> Float double-rounding counterexample
      "9.8813129e-324", "8.589973e-30", "1.1754944e-38", "3.4028235e38",
    ]
  )
  func `The Float kernel answers and is bit exact`(token: String) throws {
    let sink = try differentialCheck(
      Array(token.utf8), chunk: .max, as: Float.self, tracksKernel: true
    )
    #expect(sink.count == 1)
    #expect(sink.mismatches.isEmpty, "\(sink.mismatches)")
    #expect(sink.beyondExactCount == 1, "\(token) was inside the exact window")
    #expect(sink.kernelCount == 1, "\(token) was declined by the kernel")
  }

  @Test
  func `Edge case tokens convert exactly as Float(String) does`() throws {
    let tokens = [
      "1.00000005960464477539062",
      "1.00000005960464477539063", "1.00000005960464477539061",
      "1.00000011920928955078125", "1.00000017881393432617188",
      "16777215", "16777216", "16777217", "16777218", "16777219", "16777220",
      "33554431", "33554433", "33554435",
      "3.4028235e38", "3.4028234e38", "3.40282356779733661637539395458142568448e38",
      "3.4028236e38", "3.5e38", "1e39", "-3.4028236e38",
      "1e-45", "1.4e-45", "7e-46", "7.0064923216240853546e-46", "6.9e-46", "1e-46", "1e-50",
      "1.17549435e-38", "1.1754943e-38", "1.1754942e-38", "1.17549421069244107548702944485e-38",
      "1e-38", "1e-40", "1e-44",
      "0", "-0", "0.0", "-0.0", "0e10", "-0e-10", "0.0000000000000000000001",
      "1234567890123456789", "9999999999999999999", "1000000000000000000",
      "12345678901234567890", "18446744073709551615", "18446744073709551616",
      "1e400", "1e-400", "-1e400", "1e-330", "1e310", "1.5e-322",
      "1e10", "1e11", "1e-10", "1e-11", "-1e10", "-1e-10", "123456e10", "16777216e-10",
      "1E2", "1e+2", "1e-2", "-1.0E+0", "1234567.8", "12345678.9", "123456789.01234567",
      "0.12345678901234567890123", "-0.00000000000000000000000000001",
      "-65.613616999999977", "43.420273000000009",
    ]
    for token in tokens {
      let sink = try differentialCheck(Array(token.utf8), chunk: .max, as: Float.self)
      #expect(sink.count == 1, "\(token) produced \(sink.count) tokens")
      #expect(sink.mismatches.isEmpty, "\(sink.mismatches)")
    }
  }

  @Test
  func `The Float binary format constants describe Float`() {
    #expect(Float.streamMinExponent == -((1 << (Float.exponentBitCount - 1)) - 1))
    #expect(Float.streamInfinitePower == (1 << Float.exponentBitCount) - 1)
    #expect(
      streamFloatFromParts(
        negative: false, power: Int(Float.greatestFiniteMagnitude.exponentBitPattern),
        mantissa: UInt64(Float.greatestFiniteMagnitude.significandBitPattern), as: Float.self
      ) == .greatestFiniteMagnitude
    )
    #expect(streamMaxExactPow10(Float.self) == 10)
    #expect(streamMaxExactMagnitude(Float.self) == 1 << 24)
    #expect(Float.streamSubnormalCutoff == -38)
    #expect(Float("1e-38")!.exponent < Float.leastNormalMagnitude.exponent)
    #expect(Float("1e-37")!.exponent >= Float.leastNormalMagnitude.exponent)
  }
}
