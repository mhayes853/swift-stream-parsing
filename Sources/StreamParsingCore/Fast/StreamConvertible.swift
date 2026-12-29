// MARK: - Protocols

/// A type with a value the parser can start from.
///
/// Anything a container can hold, since an element has to exist before it can be written into.
public protocol StreamInitializable: SendableMetatype {
  /// The value a parse begins with, before any token has been written into it.
  static func streamInitialValue() -> Self
}

/// A destination for JSON string tokens.
///
/// The parser delivers a string as one or more spans of UTF-8, in order, each ending on a scalar
/// boundary; where one ends carries no meaning. A conformance accumulates them. `info` marks the
/// string's first and last calls (see ``StringInfo``), which may carry an empty span.
public protocol StreamStringConvertible: StreamInitializable {
  /// Appends one span of the string and returns whether its bytes were taken.
  ///
  /// Unbounded storage answers `.applied`. Bounded storage answers `.capacityExceeded` without
  /// taking any bytes, so a value holds exactly what it accumulated up to the last append that fit.
  @discardableResult
  mutating func streamAppend(utf8 bytes: Span<UInt8>, info: StringInfo) -> StreamApplyResult
}

/// A destination for JSON number tokens.
public protocol StreamNumberConvertible: SendableMetatype {
  /// Converts a number token, or returns `nil` to reject it, which the parser reports as a type
  /// mismatch.
  ///
  /// - Parameters:
  ///   - bytes: The token as written.
  ///   - info: The same token, lexed: its digits, scale and sign. See ``NumberInfo``, and check
  ///     `info.flags` for `.overflowed` before reading `info.magnitude`.
  init?(streamParsing bytes: Span<UInt8>, info: NumberInfo)
}

/// A destination for the JSON literals `true` and `false`.
public protocol StreamBooleanConvertible: SendableMetatype {
  /// Creates the value for a `true` or `false` token.
  init(streamParsingBoolean value: Bool)
}

/// A destination that has a value of its own for JSON `null`.
///
/// A type without one is cleared when its member is optional, and rejects `null` otherwise.
public protocol StreamNullable: SendableMetatype {
  /// The value a `null` token writes.
  static func streamNullValue() -> Self
}

// MARK: - Integers

extension FixedWidthInteger {
  // A fraction or an exponent part is rejected rather than scaled, even when it scales by nothing:
  // `1e0` is written as a float, as `1.0` is. Inlinable because through the protocol witness alone
  // it paid a metadata lookup per number, Mesh at half speed.
  @inlinable
  public init?(streamParsing bytes: Span<UInt8>, info: NumberInfo) {
    // The parser only sets a nonzero `exponent` alongside one of the two flags; the compare keeps a
    // hand-built `NumberInfo` honest.
    let notInteger = NumberInfo.Flags.fraction.rawValue | NumberInfo.Flags.exponent.rawValue
    guard info.flags.rawValue & notInteger == 0, info.exponent == 0 else { return nil }

    // Overflowing the accumulator does not mean overflowing the destination: `UInt64.max` is twenty
    // digits. Walking the token settles it.
    if info.flags.contains(.overflowed) {
      guard let rescanned = _streamRescanInteger(bytes, as: Self.self) else { return nil }
      self = rescanned
      return
    }

    if info.flags.contains(.negative) {
      // `-0` is zero, which an unsigned type holds; any other negative is out of its range.
      guard Self.isSigned else {
        guard info.magnitude == 0 else { return nil }
        self = 0
        return
      }
      // The bound is in `Self.Magnitude`, not `UInt64`: widening the other way traps past 64 bits.
      guard let magnitude = Self.Magnitude(exactly: info.magnitude),
        magnitude <= Self.min.magnitude
      else { return nil }
      if magnitude == Self.min.magnitude {
        self = Self.min
        return
      }
      self = 0 &- Self(magnitude)
      return
    }

    guard let value = Self(exactly: info.magnitude) else { return nil }
    self = value
  }
}

// MARK: - Floating point

// For types that have not opted into `StreamFastFloatConvertible`, whose conformers use the more
// constrained default.
extension BinaryFloatingPoint where Self: LosslessStringConvertible {
  @inlinable
  public init?(streamParsing bytes: Span<UInt8>, info: NumberInfo) {
    guard let value = streamParseFloatingPoint(bytes, info: info, as: Self.self, convertDecimal: {
      streamEiselLemire(magnitude: $0, exponent: $1, negative: $2, as: Self.self)
    }) else { return nil }
    self = value
  }
}

// Inlined so a concrete caller contains Clinger, its chosen kernel and the cold `String` fallback,
// with no closure allocation, metadata lookup or witness dispatch in the numeric path.
@inlinable
@inline(__always)
func streamParseFloatingPoint<T: BinaryFloatingPoint & LosslessStringConvertible>(
  _ bytes: Span<UInt8>, info: NumberInfo, as type: T.Type,
  convertDecimal: (UInt64, Int, Bool) -> T?
) -> T? {
  let flags = info.flags.rawValue
  guard flags & NumberInfo.Flags.overflowed.rawValue == 0 else {
    // More than nineteen digits: magnitude may have wrapped and must not be used.
    return streamParseFloatingPointFallback(bytes, as: T.self)
  }

  let magnitude = info.magnitude
  let exponent = Int(info.exponent)
  let negative = flags & NumberInfo.Flags.negative.rawValue != 0

  if magnitude <= streamMaxExactMagnitude(T.self) {
    let unsigned = T(magnitude)
    let significand = negative ? -unsigned : unsigned
    if exponent == 0 { return significand }
    let index = exponent < 0 ? -exponent : exponent
    if index <= streamMaxExactPow10(T.self) {
      let scale = T(streamExactPow10(index))
      // Split so a corpus with only negative exponents does not execute an fdiv for its
      // positive-exponent path as well.
      if exponent >= 0 {
        let value = significand * scale
        // Exact operands can still produce an overflowing product (e.g. Float16).
        return value.isFinite ? value : nil
      }
      return significand / scale
    }
  }

  if let value = convertDecimal(magnitude, exponent, negative) { return value }
  return streamParseFloatingPointFallback(bytes, as: T.self)
}

// `Double(streamParsing:info:)` for the sink's homogeneous routes: through the initializer, a Mesh
// element paid three frames for what is a `ucvtf` and an `fdiv`. Same tiers in the same order as
// `streamParseFloatingPoint`, so the value is bit-identical.
@inlinable
@inline(__always)
func streamParseDoubleInline(_ bytes: Span<UInt8>, info: NumberInfo) -> Double? {
  if let value = streamParseDoubleExact(info) { return value }
  return streamParseDoubleSlow(bytes, info: info)
}

// Clinger's tier alone: the value when the token is exact in `Double`, nil to say "ask the rest",
// never "invalid". No call on any path, so a caller can keep its own path frameless.
@inlinable
@inline(__always)
func streamParseDoubleExact(_ info: NumberInfo) -> Double? {
  let flags = info.flags.rawValue
  let magnitude = info.magnitude
  let exponent = Int(info.exponent)
  // `overflowed` first: a wrapped magnitude can be small.
  guard flags & NumberInfo.Flags.overflowed.rawValue == 0, magnitude <= (1 as UInt64) << 53
  else { return nil }
  let unsigned = Double(magnitude)
  let significand = flags & NumberInfo.Flags.negative.rawValue != 0 ? -unsigned : unsigned
  if exponent == 0 { return significand }
  let index = exponent < 0 ? -exponent : exponent
  guard index < streamExactPow10Count else { return nil }
  let scale = streamExactPow10(index)
  // No finiteness test: 2^53 * 10^22 is far inside `Double`'s range.
  return exponent >= 0 ? significand * scale : significand / scale
}

// `Int(streamParsing:info:)` for a token that needs no rescan: nil for anything the full
// initializer has to look at again (an overflowed accumulator) or rejects. Call-free.
@inlinable
@inline(__always)
func streamParseIntExact(_ info: NumberInfo) -> Int? {
  let notPlain =
    NumberInfo.Flags.fraction.rawValue | NumberInfo.Flags.exponent.rawValue
    | NumberInfo.Flags.overflowed.rawValue
  let flags = info.flags.rawValue
  guard flags & notPlain == 0, info.exponent == 0 else { return nil }
  let magnitude = info.magnitude
  if flags & NumberInfo.Flags.negative.rawValue != 0 {
    // `0 &- 2^63` is `Int.min`, the one negative magnitude without a positive twin.
    guard magnitude <= UInt64(Int.max) &+ 1 else { return nil }
    return 0 &- Int(truncatingIfNeeded: magnitude)
  }
  guard magnitude <= UInt64(Int.max) else { return nil }
  return Int(truncatingIfNeeded: magnitude)
}

// Eisel-Lemire alone. It is correctly rounded on the exact tier's inputs too, so a caller can skip
// Clinger's `<= 2^53` test, the branch Canada's coordinates mispredict. nil says "ask the rest": an
// overflowed accumulator, an exponent past the table, an unseparable halfway value.
//
// `@_transparent`: as `@inline(__always)` it was left a call in the sink's frameless entry, which
// then needed a frame again.
@usableFromInline
@_transparent
func streamParseDoubleKernel(_ info: NumberInfo) -> Double? {
  let flags = info.flags.rawValue
  guard flags & NumberInfo.Flags.overflowed.rawValue == 0 else { return nil }
  return streamEiselLemire(
    magnitude: info.magnitude, exponent: Int(info.exponent),
    negative: flags & NumberInfo.Flags.negative.rawValue != 0, as: Double.self
  )
}

// Inline so the kernel runs in the frame of its callers, the sink's outlined full paths.
@inlinable
@inline(__always)
func streamParseDoubleSlow(_ bytes: Span<UInt8>, info: NumberInfo) -> Double? {
  let flags = info.flags.rawValue
  if flags & NumberInfo.Flags.overflowed.rawValue == 0,
    let value = streamEiselLemire(
      magnitude: info.magnitude, exponent: Int(info.exponent),
      negative: flags & NumberInfo.Flags.negative.rawValue != 0, as: Double.self
    )
  {
    return value
  }
  return streamParseFloatingPointFallback(bytes, as: Double.self)
}

@usableFromInline
func streamParseFloatingPointFallback<T: BinaryFloatingPoint & LosslessStringConvertible>(
  _ bytes: Span<UInt8>, as type: T.Type
) -> T? {
  // Numeric tokens are ASCII, so a scalar-wise build is exact.
  var text = ""
  text.reserveCapacity(bytes.count)
  for i in 0..<bytes.count {
    text.unicodeScalars.append(Unicode.Scalar(bytes[i]))
  }
  // Swift's Float16 string initializer can parse through Float and round twice. The binary16
  // fallback uses Double, resolving exact midpoint ambiguities against the original decimal digits.
  if T.significandBitCount == 10, T.exponentBitCount == 5 {
    return streamParseHalfFallback(bytes, text: text, as: T.self)
  }
  // JSON has no infinity, so a token past the type's range is out of range rather than infinite.
  guard let parsed = T(text), parsed.isFinite else { return nil }
  return parsed
}

// No `String`, so it stays inside the Embedded subset.
@usableFromInline
func _streamRescanInteger<T: FixedWidthInteger>(_ bytes: Span<UInt8>, as type: T.Type) -> T? {
  var index = 0
  var isNegative = false
  if index < bytes.count, bytes[index] == .asciiDash {
    guard T.isSigned else { return nil }
    isNegative = true
    index &+= 1
  }
  guard index < bytes.count else { return nil }

  var magnitude = T.Magnitude.zero
  while index < bytes.count {
    let byte = bytes[index]
    guard byte >= .asciiZero, byte <= .asciiNine else { return nil }
    let (multiplied, multiplyOverflowed) = magnitude.multipliedReportingOverflow(by: 10)
    guard !multiplyOverflowed else { return nil }
    let (added, addOverflowed) = multiplied.addingReportingOverflow(
      T.Magnitude(byte &- .asciiZero)
    )
    guard !addOverflowed else { return nil }
    magnitude = added
    index &+= 1
  }

  guard isNegative else { return T(exactly: magnitude) }
  guard magnitude <= T.min.magnitude else { return nil }
  return magnitude == T.min.magnitude ? T.min : 0 &- T(magnitude)
}
