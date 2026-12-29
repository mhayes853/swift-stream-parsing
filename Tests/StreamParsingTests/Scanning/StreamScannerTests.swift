import CustomDump
import Testing

import StreamParsingCore

private struct SweepGenerator: RandomNumberGenerator {
  var state: UInt64 = 0x2026_0821_5EED_1234

  mutating func next() -> UInt64 {
    self.state ^= self.state << 13
    self.state ^= self.state >> 7
    self.state ^= self.state << 17
    return self.state
  }
}

@Suite
struct `Stream scanner tests` {
  // MARK: - Reference implementations

  // UTF-8 observation must be exact: only bytes strictly before the terminator may set it.
  private static func naiveStringRun(_ bytes: [UInt8], from: Int, to: Int) -> (Int, Bool) {
    var i = from
    var containsNonASCII = false
    while i < to {
      let byte = bytes[i]
      if byte == 0x22 || byte == 0x5C || byte < 0x20 { return (i, containsNonASCII) }
      containsNonASCII = containsNonASCII || byte >= 0x80
      i += 1
    }
    return (to, containsNonASCII)
  }

  private static func withBase<R>(_ bytes: [UInt8], _ body: (UnsafeRawPointer) -> R) -> R {
    bytes.withUnsafeBytes { body($0.baseAddress ?? UnsafeRawPointer(bitPattern: 1)!) }
  }

  private static func naiveAccumulate(
    _ bytes: [UInt8], from: Int, to: Int, into magnitude: inout UInt64
  ) -> Int {
    var index = from
    while index < to, bytes[index] &- 0x30 < 10 {
      magnitude = magnitude &* 10 &+ UInt64(bytes[index] &- 0x30)
      index += 1
    }
    return index
  }

  // MARK: - String runs

  @Test
  func `String run scanning reports end and UTF-8 observation at every length and offset`() {
    var generator = SweepGenerator()
    for length in 0...80 {
      for _ in 0..<20 {
        var bytes = (0..<length).map { _ in UInt8.random(in: 0x20...0x7E, using: &generator) }
        for index in bytes.indices where Int.random(in: 0..<8, using: &generator) == 0 {
          bytes[index] = [0x22, 0x5C, 0x00, 0x1F].randomElement(using: &generator)!
        }
        for index in bytes.indices where Int.random(in: 0..<6, using: &generator) == 0 {
          bytes[index] = UInt8.random(in: 0x80...0xFF, using: &generator)
        }
        for from in 0...length {
          let expected = Self.naiveStringRun(bytes, from: from, to: length)
          let actual = Self.withBase(bytes) { streamStringRun(base: $0, from: from, to: length) }
          expectNoDifference(actual.end, expected.0, "end, length \(length) from \(from)")
          expectNoDifference(
            actual.containsNonASCII, expected.1, "flag, length \(length) from \(from)"
          )
        }
      }
    }
  }

  @Test
  func `String run UTF-8 observation ignores bytes past the terminator`() {
    for runLength in [0, 1, 15, 16, 17, 31, 32, 33] {
      var bytes = [UInt8](repeating: 0x61, count: runLength)
      bytes.append(0x22)
      bytes.append(contentsOf: [UInt8](repeating: 0xC3, count: 40))
      let actual = Self.withBase(bytes) { streamStringRun(base: $0, from: 0, to: bytes.count) }
      expectNoDifference(actual.end, runLength, "run length \(runLength)")
      expectNoDifference(actual.containsNonASCII, false, "run length \(runLength)")
    }
  }

  @Test
  func `Long string runs agree with the reference at every high byte position`() {
    for length in [33, 40, 63, 64, 65, 96, 127, 128, 129, 160, 200] {
      for highIndex in 0..<length {
        for terminatorIndex in [length - 1, length / 2, length - 33] where terminatorIndex > 0 {
          var bytes = [UInt8](repeating: 0x61, count: length)
          bytes[highIndex] = 0xC3
          bytes[terminatorIndex] = 0x22
          let expected = Self.naiveStringRun(bytes, from: 0, to: length)
          let actual = Self.withBase(bytes) { streamStringRun(base: $0, from: 0, to: length) }
          expectNoDifference(
            actual.end, expected.0, "end, length \(length) high \(highIndex) term \(terminatorIndex)"
          )
          expectNoDifference(
            actual.containsNonASCII, expected.1,
            "flag, length \(length) high \(highIndex) term \(terminatorIndex)"
          )
        }
      }
    }
  }

  @Test
  func `Long random string runs agree with the reference`() {
    var generator = SweepGenerator()
    for length in [33, 48, 64, 96, 129, 192, 256] {
      for _ in 0..<40 {
        var bytes = (0..<length).map { _ in UInt8.random(in: 0x20...0x7E, using: &generator) }
        for index in bytes.indices where Int.random(in: 0..<10, using: &generator) == 0 {
          bytes[index] = UInt8.random(in: 0x80...0xFF, using: &generator)
        }
        for index in bytes.indices where Int.random(in: 0..<24, using: &generator) == 0 {
          bytes[index] = [0x22, 0x5C, 0x00, 0x1F].randomElement(using: &generator)!
        }
        for from in [0, 1, 7, 16, 31] where from < length {
          let expected = Self.naiveStringRun(bytes, from: from, to: length)
          let actual = Self.withBase(bytes) {
            streamStringRun(base: $0, from: from, to: length)
          }
          expectNoDifference(actual.end, expected.0, "end, length \(length) from \(from)")
          expectNoDifference(
            actual.containsNonASCII, expected.1, "flag, length \(length) from \(from)"
          )
        }
      }
    }
  }

  @Test
  func `String run scanning stops at each terminator kind`() {
    for terminator: UInt8 in [0x22, 0x5C, 0x00, 0x1F] {
      var bytes = [UInt8](repeating: 0x61, count: 40)
      bytes[33] = terminator
      let actual = Self.withBase(bytes) {
        streamStringRun(base: $0, from: 0, to: bytes.count).end
      }
      expectNoDifference(actual, 33)
    }
  }

  // MARK: - Whitespace

  @Test
  func `Whitespace run scanning classifies every byte value correctly at every position`() {
    for testByte in UInt8.min...UInt8.max {
      let isWhitespace = testByte == 0x20 || testByte == 0x09 || testByte == 0x0A || testByte == 0x0D
      for position in 0..<32 {
        var bytes = [UInt8](repeating: 0x20, count: 32)
        bytes[position] = testByte
        let expected = isWhitespace ? 32 : position
        let (guarded, vector) = Self.withBase(bytes) {
          (
            streamWhitespaceEnd(base: $0, from: 0, to: bytes.count),
            streamWhitespaceRunEnd(base: $0, from: 0, to: bytes.count)
          )
        }
        let label = "byte 0x\(String(testByte, radix: 16)) at \(position)"
        expectNoDifference(guarded, expected, label)
        expectNoDifference(vector, expected, label)
      }
    }
  }

  @Test
  func `Whitespace run scanning matches a naive scan at every length and offset`() {
    var generator = SweepGenerator()
    let whitespace: [UInt8] = [0x20, 0x09, 0x0A, 0x0D]
    for length in 0...40 {
      for _ in 0..<20 {
        var bytes = (0..<length).map { _ in whitespace.randomElement(using: &generator)! }
        for index in bytes.indices where Int.random(in: 0..<6, using: &generator) == 0 {
          bytes[index] = UInt8.random(in: 0x21...0xFF, using: &generator)
        }
        for from in 0...length {
          var expected = from
          while expected < length, whitespace.contains(bytes[expected]) { expected += 1 }
          let (guarded, vector) = Self.withBase(bytes) {
            (
              streamWhitespaceEnd(base: $0, from: from, to: length),
              streamWhitespaceRunEnd(base: $0, from: from, to: length)
            )
          }
          expectNoDifference(guarded, expected, "length \(length) from \(from)")
          expectNoDifference(vector, expected, "vector, length \(length) from \(from)")
        }
      }
    }
  }

  // MARK: - Digit runs

  @Test
  func `Digit accumulation matches a naive scan at every length and offset`() {
    var generator = SweepGenerator()
    for length in 0...40 {
      for _ in 0..<20 {
        var bytes = (0..<length).map { _ in UInt8.random(in: 0x30...0x39, using: &generator) }
        for index in bytes.indices where Int.random(in: 0..<10, using: &generator) == 0 {
          bytes[index] = UInt8.random(in: 0x20...0x2F, using: &generator)
        }
        for from in 0...length {
          var expectedMagnitude: UInt64 = 0
          let expectedEnd = Self.naiveAccumulate(
            bytes, from: from, to: length, into: &expectedMagnitude
          )
          var actualMagnitude: UInt64 = 0
          let actualEnd = Self.withBase(bytes) {
            streamAccumulateDigits(base: $0, from: from, to: length, into: &actualMagnitude)
          }
          expectNoDifference(actualEnd, expectedEnd, "length \(length) from \(from)")
          expectNoDifference(actualMagnitude, expectedMagnitude, "length \(length) from \(from)")
        }
      }
    }
  }

  @Test
  func `Digit accumulation wraps congruently with the scalar loop past the magnitude limit`() {
    for length in 19...40 {
      let bytes = (0..<length).map { UInt8(0x31 + UInt8($0 % 9)) }
      var expectedMagnitude: UInt64 = 0
      let expectedEnd = Self.naiveAccumulate(
        bytes, from: 0, to: length, into: &expectedMagnitude
      )
      var actualMagnitude: UInt64 = 0
      let actualEnd = Self.withBase(bytes) {
        streamAccumulateDigits(base: $0, from: 0, to: length, into: &actualMagnitude)
      }
      expectNoDifference(actualEnd, expectedEnd, "length \(length)")
      expectNoDifference(actualMagnitude, expectedMagnitude, "length \(length)")
    }
  }

  @Test
  func `Digit accumulation folds into a non-zero starting magnitude`() {
    let bytes = Array("123456789".utf8)
    var magnitude: UInt64 = 42
    let end = Self.withBase(bytes) {
      streamAccumulateDigits(base: $0, from: 0, to: bytes.count, into: &magnitude)
    }
    expectNoDifference(end, 9)
    expectNoDifference(magnitude, 42 * 1_000_000_000 + 123_456_789)
  }

  // MARK: - Number runs

  private static func isNumberClassByte(_ byte: UInt8) -> Bool {
    byte &- 0x30 < 10 || byte == 0x2E || byte == 0x2B || byte == 0x2D || (byte | 0x20) == 0x65
  }

  @Test
  func `Number run scanning classifies every byte value correctly at every lane`() {
    for testByte: UInt8 in 0...255 {
      let expected = Self.isNumberClassByte(testByte)
      for position in 0..<16 {
        var bytes = [UInt8](repeating: 0x30, count: 16)
        bytes[position] = testByte
        let expectedEnd = expected ? 16 : position
        let (vector, portable) = Self.withBase(bytes) {
          (
            streamNumberRunEnd(base: $0, from: 0, to: bytes.count),
            streamNumberRunEndPortable(base: $0, from: 0, to: bytes.count)
          )
        }
        expectNoDifference(vector, expectedEnd, "byte 0x\(String(testByte, radix: 16)) at \(position)")
        expectNoDifference(portable, expectedEnd, "byte 0x\(String(testByte, radix: 16)) at \(position)")
      }
    }
  }

  @Test
  func `Number run scanning matches a naive scan at every length and offset`() {
    var generator = SweepGenerator()
    for length in 0...40 {
      for _ in 0..<20 {
        var bytes = (0..<length).map { _ in UInt8.random(in: 0x30...0x39, using: &generator) }
        for index in bytes.indices where Int.random(in: 0..<6, using: &generator) == 0 {
          bytes[index] = [0x2E, 0x2B, 0x2D, 0x45, 0x65, 0x20].randomElement(using: &generator)!
        }
        var expected = 0
        while expected < length, Self.isNumberClassByte(bytes[expected]) { expected += 1 }
        let (vector, portable) = Self.withBase(bytes) {
          (
            streamNumberRunEnd(base: $0, from: 0, to: length),
            streamNumberRunEndPortable(base: $0, from: 0, to: length)
          )
        }
        expectNoDifference(vector, expected, "length \(length)")
        expectNoDifference(portable, expected, "length \(length)")
      }
    }
  }
}

@Suite
struct `Key word tests` {
  private static func word(_ key: String) -> UInt64 {
    let bytes = Array(key.utf8)
    return bytes.withUnsafeBufferPointer { Span(_unsafeElements: $0)._streamPaddedLeadingWord() }
  }

  @Test
  func `Padded words match hand computed little endian values`() {
    expectNoDifference(Self.word("id"), 0x0000_0000_0000_6469)
    expectNoDifference(Self.word("name"), 0x0000_0000_656D_616E)
    expectNoDifference(Self.word("isActive"), 0x6576_6974_6341_7369)
    expectNoDifference(Self.word(""), 0)
  }

  @Test
  func `Short keys of differing length produce differing words`() {
    expectNoDifference(Self.word("name") != Self.word("names"), true)
    expectNoDifference(Self.word("a") != Self.word("aa"), true)
    expectNoDifference(Self.word("id") != Self.word("di"), true)
  }

  @Test
  func `Long keys share a word only through their first eight bytes`() {
    expectNoDifference(Self.word("descriptionLong"), Self.word("descriptionShort"))
    expectNoDifference(Self.word("descriptionLong"), Self.word("descript"))
  }

  private static func referenceWord(_ bytes: [UInt8], at start: Int) -> UInt64 {
    var word: UInt64 = 0
    var i = start
    while i < Swift.min(bytes.count, start &+ 8) {
      word |= UInt64(bytes[i]) << ((i &- start) &* 8)
      i &+= 1
    }
    return word
  }

  @Test
  func `Padded words agree with the byte loop at every length and offset`() {
    for count in 0...24 {
      // Distinct, non-zero, and not ascending, so a swapped byte or a wrong shift shows up.
      let bytes = (0..<count).map { UInt8(truncatingIfNeeded: ($0 &* 37) ^ 0xA5 | 1) }
      for start in 0...count {
        let actual = bytes.withUnsafeBufferPointer {
          Span(_unsafeElements: $0)._streamPaddedWord(at: start)
        }
        expectNoDifference(actual, Self.referenceWord(bytes, at: start), "count \(count), start \(start)")
      }
    }
  }

  @Test
  func `A negative start stops the program and a start past the end reads zero`() async {
    await #expect(processExitsWith: .failure) {
      let bytes: [UInt8] = [0x69, 0x64]
      _ = bytes.withUnsafeBufferPointer { Span(_unsafeElements: $0)._streamPaddedWord(at: -6) }
    }
    let past = [UInt8]([0x69, 0x64]).withUnsafeBufferPointer {
      Span(_unsafeElements: $0)._streamPaddedWord(at: 5)
    }
    expectNoDifference(past, 0)
  }
}
