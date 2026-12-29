import Foundation
import Testing

@testable import StreamParsingCore

// Which of the three kernels behind `Double(streamParsing:info:)` answers a token (an exact
// significand-times-power-of-ten path, Eisel-Lemire, or a `String` round trip) is an implementation
// detail. The answer is not: every token must come back correctly rounded, which is what
// `Double(String)` returns. The corpora go through the real parser so the `NumberInfo` under test
// is the one it actually produces.
//
// A token that scales out of range is `nil` here and `infinity` from the standard library, because
// JSON has no infinity, so the oracle is normalised to `nil` for anything non-finite.

// MARK: - Shared differential machinery

typealias StreamDifferentialFloat =
  StreamFastFloatConvertible

// Holds the text too, so a failure names the token rather than an index.
struct DifferentialSink<T: StreamDifferentialFloat>: StreamParseSink {
  var streamFailure: StreamSinkFailure?
  private(set) var count = 0
  private(set) var nilCount = 0
  // Tokens the exact path provably cannot serve, and how many of those Eisel-Lemire answered: a
  // regression that silently went back to the `String` fallback would pass every equality check in
  // these files. Both cost a kernel call per token, so only the rows that assert on them count
  // them.
  private(set) var beyondExactCount = 0
  private(set) var kernelCount = 0
  private(set) var mismatches: [String] = []
  private let tracksKernel: Bool
  private let parseReference: @Sendable (String) -> T?

  init(
    tracksKernel: Bool = false,
    oracle: @escaping @Sendable (String) -> T? = { T($0) }
  ) {
    self.tracksKernel = tracksKernel
    self.parseReference = oracle
  }

  mutating func number(_ bytes: Span<UInt8>, info: NumberInfo) {
    let text = bytes.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
    self.count += 1

    if self.tracksKernel {
      let exponent = Int(info.exponent)
      let maxPow10 = streamMaxExactPow10(T.self)
      if !info.flags.contains(.overflowed),
        info.magnitude > streamMaxExactMagnitude(T.self)
          || exponent > maxPow10 || exponent < -maxPow10
      {
        self.beyondExactCount += 1
        let direct = T.streamConvertDecimal(
          magnitude: info.magnitude,
          exponent: exponent,
          negative: info.flags.contains(.negative)
        )
        if direct != nil { self.kernelCount += 1 }
      }
    }

    let oracle = self.parseReference(text).flatMap { $0.isFinite ? $0 : nil }
    let value = T(streamParsing: bytes, info: info)
    if value == nil { self.nilCount += 1 }
    // The sink's homogeneous `Double` routes convert through `streamParseDoubleInline`, a split of
    // the same tiers; it must agree with the initializer bit for bit on every token.
    if T.self == Double.self {
      let split = streamParseDoubleInline(bytes, info: info)
      let agrees =
        switch (split, value as! Double?) {
        case (nil, nil): true
        case let (split?, value?): split.bitPattern == value.bitPattern
        default: false
        }
      if !agrees, self.mismatches.count < 16 {
        self.mismatches.append("\(text): streamParseDoubleInline disagrees with the initializer")
      }
      // The SIMD lane route asks Eisel-Lemire first, exact-tier tokens included: whenever the
      // kernel answers, the answer must be the initializer's.
      if let kernel = streamParseDoubleKernel(info),
        kernel.bitPattern != (value as! Double?)?.bitPattern, self.mismatches.count < 16
      {
        self.mismatches.append("\(text): streamParseDoubleKernel disagrees with the initializer")
      }
    }
    switch (value, oracle) {
    case (nil, nil):
      return
    case let (value?, oracle?) where streamBitParts(value) == streamBitParts(oracle):
      return
    default:
      guard self.mismatches.count < 16 else { return }
      self.mismatches.append("\(text): got \(streamDescribe(value)) want \(streamDescribe(oracle))")
    }
  }

  mutating func key(_ bytes: Span<UInt8>) {}
  mutating func beginObject() -> StreamContainerDisposition { .stream }
  mutating func endObject() {}
  mutating func beginArray() -> StreamContainerDisposition { .stream }
  mutating func endArray() {}
  mutating func stringBegin() {}
  mutating func stringChunk(_ bytes: Span<UInt8>) {}
  mutating func stringEnd() {}
  mutating func boolean(_ value: Bool) {}
  mutating func null() {}
}

// `BinaryFloatingPoint` has no `bitPattern`; sign plus the two raw patterns *is* the encoding.
// Comparing it rather than `==` keeps `-0` from passing as `0`. No token here produces a NaN.
private func streamBitParts<T: BinaryFloatingPoint>(
  _ value: T
) -> (FloatingPointSign, T.RawExponent, T.RawSignificand) {
  (value.sign, value.exponentBitPattern, value.significandBitPattern)
}

private func streamDescribe<T: BinaryFloatingPoint>(_ value: T?) -> String {
  guard let value else { return "nil" }
  let parts = streamBitParts(value)
  return "\(parts.0 == .minus ? "-" : "+")\(String(UInt64(parts.1), radix: 16))"
    + ":\(String(UInt64(parts.2), radix: 16))"
}

func differentialCheck<T: StreamDifferentialFloat>(
  _ bytes: [UInt8],
  chunk: Int,
  as type: T.Type,
  tracksKernel: Bool = false,
  oracle: @escaping @Sendable (String) -> T? = { T($0) }
) throws -> DifferentialSink<T> {
  var sink = DifferentialSink<T>(tracksKernel: tracksKernel, oracle: oracle)
  try feed(bytes, chunk: chunk, into: &sink)
  return sink
}

// MARK: - Double

@Suite
struct `Double conversion differential tests` {
  @Test(arguments: ["canada.json", "mesh.json"])
  func `Every number in a float corpus converts exactly as Double(String) does`(
    name: String
  ) throws {
    let bytes = try #require(streamBenchmarkCorpus(name))
    let sink = try differentialCheck(bytes, chunk: .max, as: Double.self)
    #expect(sink.mismatches.isEmpty, "\(name): \(sink.mismatches)")
    #expect(sink.count > 1000)
    // The string fallback is correct but slow, so a change that started routing the corpus
    // through it would pass the equality check above while undoing the point of the kernels.
    #expect(sink.nilCount == 0)
  }

  // A token split across a chunk boundary is reassembled in the parser's buffer and reaches the
  // conversion as a different `Span` carrying the same `NumberInfo`.
  @Test
  func `A chunked float corpus converts identically`() throws {
    let bytes = try #require(streamBenchmarkCorpus("canada.json"))
    let sink = try differentialCheck(bytes, chunk: 4093, as: Double.self)
    #expect(sink.mismatches.isEmpty, "\(sink.mismatches)")
    #expect(sink.nilCount == 0)
  }

  @Test
  func `Edge case tokens convert exactly as Double(String) does`() throws {
    let tokens = [
      // Canada's own shape, and the digits past what a Double significand can hold.
      "-65.613616999999977", "43.420273000000009", "1.7976931348623157",
      "123456789012345678", "1234567890123456789", "12345678901234567890",
      "9007199254740993", "9007199254740992", "9007199254740991",
      "18446744073709551615", "18446744073709551616",
      // Leading zeros, in the integer part and in the fraction.
      "0", "-0", "0.0", "-0.0", "0.000000000000000123", "0.0000000000000000000001",
      // The exact path's edges: 10^22 is the last exactly representable power of ten.
      "1e22", "1e23", "1e-22", "1e-23", "-1e22", "-1e-22",
      // Subnormals and the ends of the range.
      "5e-324", "4.9e-324", "2.5e-324", "2.2250738585072014e-308",
      "2.2250738585072011e-308", "1.7976931348623157e308",
      "1e-308", "1e-310", "1e-320", "1e-323", "1e308", "1e-400", "1e400", "-1e400",
      // Halfway cases a 55-bit approximation cannot separate on its own.
      "7.8459735791271921e65", "3.5844466002796428e+298", "9.881312916824931e-324",
      // Exponent spellings.
      "1E2", "1e+2", "1e-2", "-1e-2", "1.0e0", "-1.0E+0",
      // Long digit runs, which cross the eight-digit block boundary in the accumulator.
      "1234567.8", "12345678.9", "123456789.01234567", "0.12345678901234567890123",
      "-0.00000000000000000000000000001", "1000000000000000000000",
    ]
    for token in tokens {
      let sink = try differentialCheck(Array(token.utf8), chunk: .max, as: Double.self)
      #expect(sink.count == 1, "\(token) produced \(sink.count) tokens")
      #expect(sink.mismatches.isEmpty, "\(sink.mismatches)")
    }
  }

  // 1-22 significant digits, so the exact path's 2^53 edge, Eisel-Lemire and the overflowed
  // accumulator all occur, with exponents across the exact window, the table and beyond the range.
  // Seeded, so a failure reproduces.
  @Test
  func `Random decimals convert exactly as Double(String) does`() throws {
    var generator = `Escaped tail block tests`.Generator(state: 0x5EED_F10A7)
    var text = "["
    for index in 0..<20_000 {
      if index > 0 { text += "," }
      if generator.next() & 1 == 0 { text += "-" }
      let digitCount = Int(generator.next() % 22) + 1
      var digits = ""
      for position in 0..<digitCount {
        let digit = generator.next() % 10
        digits += String(position == 0 && digitCount > 1 ? max(digit, 1) : digit)
      }
      switch generator.next() % 4 {
      case 0:
        text += digits
      case 1:
        let split = Int(generator.next() % UInt64(digitCount))
        text += split == 0 ? "0." + digits : String(digits.prefix(split)) + "." + digits.dropFirst(split)
      case 2:
        let exponent = Int(generator.next() % 60) - 30
        text += digits + "e\(exponent)"
      default:
        let exponent = Int(generator.next() % 700) - 350
        text += digits.prefix(1) + (digitCount > 1 ? "." + digits.dropFirst() : "") + "E\(exponent)"
      }
    }
    text += "]"
    let sink = try differentialCheck(Array(text.utf8), chunk: .max, as: Double.self)
    #expect(sink.count == 20_000)
    #expect(sink.mismatches.isEmpty, "\(sink.mismatches)")
  }

  // The kernel is parameterised on these constants, and a wrong one is a silently wrong conversion
  // in a corner the differential above may not reach.
  @Test
  func `The Double binary format constants describe Double`() {
    #expect(Double.streamMinExponent == -1023)
    #expect(Double.streamInfinitePower == 0x7FF)
    #expect(streamMaxExactPow10(Double.self) == 22)
    #expect(streamMaxExactMagnitude(Double.self) == 1 << 53)
  }
}
