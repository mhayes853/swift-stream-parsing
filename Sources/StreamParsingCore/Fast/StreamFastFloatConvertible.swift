/// Binary floating-point type with a fast decimal conversion hook.
///
/// Parsing tries Clinger's exact path, ``streamConvertDecimal(magnitude:exponent:negative:)``
/// (defaulting to Eisel–Lemire for up to 64-bit significands), and finally a complete-token
/// `LosslessStringConvertible` fallback (used directly on accumulator overflow).
public protocol StreamFastFloatConvertible:
  BinaryFloatingPoint, LosslessStringConvertible, StreamNumberConvertible
{
  /// Converts `(-1)^negative * magnitude * 10^exponent`, finite and rounded to nearest-even
  /// (preserving `-0.0` and allowing underflow to signed zero).
  ///
  /// Return `nil` to defer to the complete-token fallback rather than rejecting the input.
  static func streamConvertDecimal(
    magnitude: UInt64,
    exponent: Int,
    negative: Bool
  ) -> Self?
}

extension StreamFastFloatConvertible {
  @inlinable
  public static func streamConvertDecimal(
    magnitude: UInt64,
    exponent: Int,
    negative: Bool
  ) -> Self? {
    streamEiselLemire(
      magnitude: magnitude,
      exponent: exponent,
      negative: negative,
      as: Self.self
    )
  }

  @inlinable
  public init?(streamParsing bytes: Span<UInt8>, info: NumberInfo) {
    guard
      let value = streamParseFloatingPoint(
        bytes,
        info: info,
        as: Self.self,
        convertDecimal: Self.streamConvertDecimal
      )
    else { return nil }
    self = value
  }
}
