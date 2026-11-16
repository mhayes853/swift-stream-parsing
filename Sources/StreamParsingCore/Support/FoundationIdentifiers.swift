#if Foundation && canImport(Foundation)
  import Foundation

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
  /// and never allocates. Either case is accepted, as `UUID(uuidString:)` accepts it, and the
  /// hyphens must sit where that writes them (8-4-4-4-12). A character out of place fails the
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
