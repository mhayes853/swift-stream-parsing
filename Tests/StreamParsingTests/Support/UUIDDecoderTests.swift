#if Foundation && canImport(Foundation)
  import CustomDump
  import Foundation
  import Testing

  @testable import StreamParsingCore

  // The three ways a UUID string decodes -- the platform's vector kernel (`takeWhole`), the SWAR
  // words it falls back to without one (`takeWords`), and one character at a time (`take`, through
  // `streamAppend` in two spans) -- must agree on every input, valid or not. Only one vector
  // kernel runs on a given machine, and on an AVX2 machine nothing else reaches `takeWords`.
  @Suite
  struct `UUID Decoder Tests` {
    private static func decoded(_ text: [UInt8]) -> (vector: UUID?, words: UUID?, scalar: UUID?) {
      var vector = StreamUUIDPartial()
      var words = StreamUUIDPartial()
      let vectorTook = text.withUnsafeBufferPointer { vector.takeWhole($0) }
      let wordsTook = text.withUnsafeBufferPointer { words.takeWords($0) }
      var scalar = StreamUUIDPartial()
      let split = text.count / 2
      let first = Array(text[..<split])
      let second = Array(text[split...])
      var accepted = first.withUnsafeBufferPointer {
        scalar.streamAppend(utf8: Span(_unsafeElements: $0), info: StringInfo(flags: .begin))
      } == .applied
      accepted =
        accepted
        && second.withUnsafeBufferPointer {
          scalar.streamAppend(utf8: Span(_unsafeElements: $0), info: StringInfo(flags: .end))
        } == .applied
      return (
        vectorTook ? vector.uuid : nil,
        wordsTook ? words.uuid : nil,
        accepted ? scalar.uuid : nil
      )
    }

    @Test
    func `Every Decoder Agrees On Random UUIDs In Both Cases`() {
      var generator = SystemRandomNumberGenerator()
      for _ in 0..<2_000 {
        let uuid = UUID()
        _ = generator.next()
        for text in [uuid.uuidString, uuid.uuidString.lowercased()] {
          let result = Self.decoded(Array(text.utf8))
          expectNoDifference(result.vector, uuid)
          expectNoDifference(result.words, uuid)
          expectNoDifference(result.scalar, uuid)
        }
      }
    }

    // Every byte value at every position, against the strict form: a hyphen where one belongs, a
    // hex digit of either case everywhere else. Not against `UUID(uuidString:)`: on Linux it is
    // sscanf-like and accepts whitespace and a sign inside a group (194 of these 9,216 inputs).
    @Test
    func `Every Decoder Agrees On Every Byte At Every Position`() {
      let valid = Array("E621E1F8-C36C-495A-93FC-0C247A3E6E5F".utf8)
      for position in 0..<valid.count {
        for byte in UInt8.min...UInt8.max {
          var text = valid
          text[position] = byte
          let isHex =
            (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
            || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte | 0x20)
          let fits = [8, 13, 18, 23].contains(position) ? byte == UInt8(ascii: "-") : isHex
          let expected = fits ? UUID(uuidString: String(decoding: text, as: UTF8.self)) : nil
          let result = Self.decoded(text)
          #expect(fits == (expected != nil))
          #expect(result.vector == expected, "vector at \(position), byte \(byte)")
          #expect(result.words == expected, "words at \(position), byte \(byte)")
          #expect(result.scalar == expected, "scalar at \(position), byte \(byte)")
        }
      }
    }
  }
#endif
