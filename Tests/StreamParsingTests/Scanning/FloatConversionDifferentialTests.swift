import Testing

@testable import StreamParsingCore

// `Float`'s instantiation of Eisel-Lemire is what has to be tested, not the algorithm: a kernel
// that computed a `Double` and narrowed would pass a loose tolerance check and still be wrong,
// because decimal -> `Double` -> `Float` rounds twice. So the oracle is `Float(String)` and the
// comparison is bit-for-bit.
//
// Non-finite answers are normalised to `nil` as in `DoubleConversionDifferentialTests`, which bites
// far more often here: `1e39` is an ordinary `Double`.

@Suite
struct `Float conversion differential tests` {
  // Shared by the two rows that read `canada.json` whole, so its 2.2 MB are parsed once. A `Result`
  // rather than an optional so a parse failure is still raised by whichever row runs first instead
  // of being reported as a missing corpus.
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

  // A token split across a chunk boundary is reassembled in the parser's buffer and reaches the
  // conversion as a different `Span` carrying the same `NumberInfo`.
  @Test
  func `A chunked float corpus converts identically for Float`() throws {
    let bytes = try #require(streamBenchmarkCorpus("canada.json"))
    let sink = try differentialCheck(bytes, chunk: 4093, as: Float.self)
    #expect(sink.mismatches.isEmpty, "\(sink.mismatches)")
    #expect(sink.nilCount == 0)
  }

  // Essentially every token in `canada.json` is outside `Float`'s exact window (a 2^24 significand
  // and 10^±10), so the kernel, not the `String` fallback, has to be what answers it.
  @Test
  func `Float reaches the Eisel-Lemire kernel rather than the string fallback`() throws {
    let sink = try #require(try Self.canada.get())
    #expect(sink.beyondExactCount > sink.count / 2)
    // And the kernel declines only the handful of halfway cases it refuses to guess at.
    let declined = sink.beyondExactCount - sink.kernelCount
    #expect(
      declined * 100 < sink.beyondExactCount,
      "kernel declined \(declined) of \(sink.beyondExactCount)"
    )
  }

  // An exact halfway value such as `16777217` is *not* in this list on purpose: the round-to-even
  // window makes the kernel decline it, and the edge case table below is where its answer is
  // checked.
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
      // Halfway points of the 24-bit significand.
      "1.00000005960464477539062",  // exactly halfway between 1 and nextUp(1)
      "1.00000005960464477539063", "1.00000005960464477539061",
      "1.00000011920928955078125", "1.00000017881393432617188",
      "16777215", "16777216", "16777217", "16777218", "16777219", "16777220",
      "33554431", "33554433", "33554435",
      // The top of the range and the overflow boundary: the largest decimal that still rounds to
      // greatestFiniteMagnitude, and the first that does not.
      "3.4028235e38", "3.4028234e38", "3.40282356779733661637539395458142568448e38",
      "3.4028236e38", "3.5e38", "1e39", "-3.4028236e38",
      // Subnormals, the smallest one, the round-to-zero boundary and the normal/subnormal seam.
      "1e-45", "1.4e-45", "7e-46", "7.0064923216240853546e-46", "6.9e-46", "1e-46", "1e-50",
      "1.17549435e-38", "1.1754943e-38", "1.1754942e-38", "1.17549421069244107548702944485e-38",
      "1e-38", "1e-40", "1e-44",
      // Zeros and signs.
      "0", "-0", "0.0", "-0.0", "0e10", "-0e-10", "0.0000000000000000000001",
      // 19-digit magnitudes, and the twenty-digit token whose accumulator has wrapped.
      "1234567890123456789", "9999999999999999999", "1000000000000000000",
      "12345678901234567890", "18446744073709551615", "18446744073709551616",
      // Exponents past the 128-bit table's ends, and past Float's range in both directions.
      "1e400", "1e-400", "-1e400", "1e-330", "1e310", "1.5e-322",
      // The exact path's own edges for Float: 10^10 is the last exactly representable power.
      "1e10", "1e11", "1e-10", "1e-11", "-1e10", "-1e-10", "123456e10", "16777216e-10",
      // Ordinary shapes, exponent spellings, long digit runs.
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

  // Checked against the type rather than against the literals they are written as: a wrong one is a
  // silently wrong conversion in a corner the differential above may not reach.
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
    // `10^k` is exact in Float up to k = 10 (5^10 < 2^24) and not beyond.
    #expect(streamMaxExactPow10(Float.self) == 10)
    #expect(streamMaxExactMagnitude(Float.self) == 1 << 24)
    // Above the cutoff no significand can produce a subnormal; at it, 1e-38 is one.
    #expect(Float.streamSubnormalCutoff == -38)
    #expect(Float("1e-38")!.exponent < Float.leastNormalMagnitude.exponent)
    #expect(Float("1e-37")!.exponent >= Float.leastNormalMagnitude.exponent)
  }
}
