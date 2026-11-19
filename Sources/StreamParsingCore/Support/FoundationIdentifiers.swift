#if Foundation && canImport(Foundation)
  import Foundation
  import StreamParsingShims

  // MARK: - URL

  /// Reads a URL from its string, as `JSONDecoder` does: `URL(string:)` on the whole text, once
  /// the closing quote arrives.
  ///
  /// `URL`'s partial is `ConvertedPartial<StreamURLConversion>`, so while the string streams in, its
  /// text so far is readable from `source`, and `value` holds the URL once it is complete. A
  /// string `URL(string:)` rejects fails the parse with
  /// ``StreamSinkFailure/Reason/conversionFailed``.
  ///
  /// Public so a stricter or looser reading can be written as its own strategy and named with
  /// `@StreamParseableMember(completedConversion:)` in its place.
  public enum StreamURLConversion: StreamCompletedValueConversion {
    public typealias Source = StreamString
    public typealias Value = URL

    /// The string is not one `URL(string:)` accepts.
    public struct ConversionError: Error, Hashable, Sendable {
      public init() {}
    }

    public static func convertToValue(_ source: borrowing Source.View) throws(ConversionError)
      -> URL
    {
      guard let url = URL(string: String(source.value)) else { throw ConversionError() }
      return url
    }

    public static func convertFromValue(_ value: URL) -> StreamString {
      StreamString(value.absoluteString)
    }
  }

  // `about:blank` is the URL a total conversion falls back to: `URL` has no empty value, and this
  // is the one RFC 6694 reserves for "no content".
  extension URL: StreamInitializable {
    public static func streamInitialValue() -> URL { URL(string: "about:blank")! }
  }

  extension URL: StreamParseable {
    public typealias Partial = ConvertedPartial<StreamURLConversion>

    public var streamPartialValue: ConvertedPartial<StreamURLConversion> {
      ConvertedPartial(value: self)
    }

    /// The URL a partial holds once its string completed, or `nil` while it is streaming.
    public init?(streamPartial: ConvertedPartial<StreamURLConversion>) {
      guard let url = streamPartial.value else { return nil }
      self = url
    }
  }

  // MARK: - UUID

  /// The partial state of a `UUID` being read from its string, `E621E1F8-C36C-495A-93FC-0C247A3E6E5F`.
  ///
  /// Each hexadecimal digit is decoded as it arrives, so the value holds sixteen bytes and a count
  /// and never allocates. Hex digits of either case are accepted and the hyphens must sit where
  /// `uuidString` writes them (8-4-4-4-12): the RFC 9562 form. That is stricter than
  /// `UUID(uuidString:)` on Linux, which also takes whitespace or a sign inside a group. A character out of place fails the
  /// parse as soon as it arrives, and a string that closes short of 36 characters fails it at the
  /// closing quote, both with ``StreamSinkFailure/Reason/conversionFailed``.
  public struct StreamUUIDPartial: Hashable, Sendable {
    // The digits so far, most significant first: `high` takes the first sixteen, `low` the rest.
    private var high: UInt64 = 0
    private var low: UInt64 = 0
    // Characters accepted, hyphens included (0 ... 36).
    private var length: UInt8 = 0
    // A character was rejected: the sink still hands over the rest of the string, since it reports
    // the failure at the closing quote, and every later append is refused unread.
    private var rejected = false

    /// Creates an empty partial.
    public init() {}

    /// Creates a complete partial holding `uuid`.
    public init(_ uuid: UUID) {
      var bytes = uuid.uuid
      withUnsafeBytes(of: &bytes) { raw in
        self.high = UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: 0, as: UInt64.self))
        self.low = UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
      }
      self.length = 36
    }

    /// The UUID, once all 32 digits have arrived; `nil` before.
    public var uuid: UUID? {
      guard self.length == 36, !self.rejected else { return nil }
      var bytes: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
      withUnsafeMutableBytes(of: &bytes) { raw in
        raw.storeBytes(of: self.high.bigEndian, toByteOffset: 0, as: UInt64.self)
        raw.storeBytes(of: self.low.bigEndian, toByteOffset: 8, as: UInt64.self)
      }
      return UUID(uuid: bytes)
    }

    // The whole string in one span, the common case, decoded at once rather than one dependent
    // shift per digit (~90 ns a UUID): a vector kernel where there is one (`StreamParsingShims.h`,
    // `AVX2.c`, adapted from swift-uuidv7), eight characters per 64-bit word otherwise. Anything
    // either rejects goes through `take(_:)`, which finds the exact character and records it.
    @inline(__always)
    mutating func takeWhole(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
      let base = UnsafeRawPointer(bytes.baseAddress.unsafelyUnwrapped)
      #if arch(arm64)
        return self.takeDecoded(stream_parsing_uuid_decode_neon(base))
      #elseif arch(x86_64)
        // Out of line, as every AVX2 kernel is: a call and the feature check per UUID.
        guard streamHasAVX2 else { return self.takeWords(bytes) }
        return self.takeDecoded(stream_parsing_uuid_decode_avx2(base))
      #else
        return self.takeWords(bytes)
      #endif
    }

    // The kernels return the bytes in string order, loaded as two little-endian words.
    @inline(__always)
    mutating func takeDecoded(_ words: stream_parsing_uuid_words) -> Bool {
      guard words.valid != 0 else { return false }
      self.high = UInt64(bigEndian: words.first)
      self.low = UInt64(bigEndian: words.second)
      self.length = 36
      return true
    }

    // Eight characters per 64-bit word (SWAR); a 4-character group is decoded as a word whose
    // upper half is '0's.
    @inline(__always)
    mutating func takeWords(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
      let base = UnsafeRawPointer(bytes.baseAddress.unsafelyUnwrapped)
      guard bytes[8] == UInt8(ascii: "-"), bytes[13] == UInt8(ascii: "-"),
        bytes[18] == UInt8(ascii: "-"), bytes[23] == UInt8(ascii: "-")
      else { return false }
      // First character in the top byte, so it lands in the top nibble.
      @inline(__always) func word8(_ offset: Int) -> UInt64 {
        UInt64(bigEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
      }
      @inline(__always) func word4(_ offset: Int) -> UInt64 {
        0x3030_3030_0000_0000
          | UInt64(UInt32(bigEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
      }
      let words = (
        word8(0), word4(9), word4(14), word4(19), word8(24), word4(32)
      )
      var valid = true
      @inline(__always) func decode(_ word: UInt64) -> UInt64 {
        // Byte-wise constants, spelled out: `&` and `&*` share a precedence, so `word & 0x0F &* ones`
        // would multiply the masked word.
        let high: UInt64 = 0x8080_8080_8080_8080
        let ones: UInt64 = 0x0101_0101_0101_0101
        let nibbles: UInt64 = 0x0F0F_0F0F_0F0F_0F0F
        // Every byte ASCII, so the biased sums below carry nothing into the next byte.
        let ascii = word & high == 0
        // b + 0x50 has bit 7 set from '0' up; b + 0x46 from ':' up. Both cases for the letters.
        let digit = (word &+ 0x5050_5050_5050_5050) & ~(word &+ 0x4646_4646_4646_4646) & high
        let folded = word | 0x2020_2020_2020_2020
        let letter = (folded &+ 0x1F1F_1F1F_1F1F_1F1F) & ~(folded &+ 0x1919_1919_1919_1919) & high
        valid = valid && ascii && (digit | letter) == high
        // A letter's bit 6 is set and a digit's is not: `b & 0xF`, plus 9 for a letter.
        var value = (word & nibbles) &+ ((word &>> 6) & ones) &* 9
        value = (value | (value &>> 4)) & 0x00FF_00FF_00FF_00FF
        value = (value | (value &>> 8)) & 0x0000_FFFF_0000_FFFF
        return (value | (value &>> 16)) & 0xFFFF_FFFF
      }
      let high =
        decode(words.0) &<< 32 | (decode(words.1) & 0xFFFF) &<< 16 | (decode(words.2) & 0xFFFF)
      let low =
        (decode(words.3) & 0xFFFF) &<< 48 | decode(words.4) &<< 16 | (decode(words.5) & 0xFFFF)
      guard valid else { return false }
      self.high = high
      self.low = low
      self.length = 36
      return true
    }

    // Takes one character, or answers false. Hyphens are at 8, 13, 18 and 23; the digits before
    // position 19 (the first sixteen) go to `high`.
    private mutating func take(_ byte: UInt8) -> Bool {
      let position = self.length
      guard position < 36 else { return false }
      switch position {
      case 8, 13, 18, 23:
        guard byte == UInt8(ascii: "-") else { return false }
      default:
        let digit: UInt8
        let decimal = byte &- UInt8(ascii: "0")
        if decimal < 10 {
          digit = decimal
        } else {
          // Folding to lowercase maps `A`-`F` onto `a`-`f`, and nothing else onto them.
          let letter = (byte | 0x20) &- UInt8(ascii: "a")
          guard letter < 6 else { return false }
          digit = letter &+ 10
        }
        if position < 19 {
          self.high = self.high &<< 4 | UInt64(digit)
        } else {
          self.low = self.low &<< 4 | UInt64(digit)
        }
      }
      self.length = position &+ 1
      return true
    }
  }

  extension StreamUUIDPartial: StreamStringConvertible {
    public static func streamInitialValue() -> Self { Self() }

    @discardableResult
    public mutating func streamAppend(utf8 bytes: Span<UInt8>, info: StringInfo) -> StreamApplyResult {
      // A string reopened under a repeated key starts over.
      if info.flags.contains(.begin) { self = Self() }
      guard !self.rejected else { return .conversionFailed }
      // All 36 characters in one span. Not gated on `.end`: the parser hands the closing quote over
      // as its own empty call, and a character after the 36th is still rejected by `take(_:)`.
      if self.length == 0, bytes.count == 36,
        bytes.withUnsafeBufferPointer({ self.takeWhole($0) })
      {
        return .applied
      }
      for index in bytes.indices where !self.take(bytes[index]) {
        self.rejected = true
        return .conversionFailed
      }
      if info.flags.contains(.end), self.length != 36 {
        self.rejected = true
        return .conversionFailed
      }
      return .applied
    }
  }

  extension StreamUUIDPartial: StreamPartial {}

  extension StreamUUIDPartial: StreamParseable {
    public typealias Partial = Self
  }

  // The nil UUID, all zeros, is what a total conversion falls back to.
  extension UUID: StreamInitializable {
    public static func streamInitialValue() -> UUID {
      UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    }
  }

  extension UUID: StreamParseable {
    public typealias Partial = StreamUUIDPartial

    public var streamPartialValue: StreamUUIDPartial {
      StreamUUIDPartial(self)
    }

    /// The UUID a partial holds once all 32 digits have arrived, or `nil` before.
    public init?(streamPartial: StreamUUIDPartial) {
      guard let uuid = streamPartial.uuid else { return nil }
      self = uuid
    }
  }
#endif
