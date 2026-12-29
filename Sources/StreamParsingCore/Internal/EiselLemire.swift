import StreamParsingShims

// Eisel-Lemire fast float conversion; declines (`nil`) on an all-ones low word or unseparable
// halfway tie (~0.2%), leaving those to the `String` fallback.

@inlinable
package var streamPow10MinExponent: Int { Int(STREAM_PARSING_POW10_128_MIN_EXPONENT) }

@inlinable
package var streamPow10MaxExponent: Int { Int(STREAM_PARSING_POW10_128_MAX_EXPONENT) }

// MARK: - Binary format

// Logical format properties (including Float80's implicit leading bit); must constant-fold on
// specialization.
extension BinaryFloatingPoint {
  // Negative bias (smallest normal exponent is 1 - bias).
  @inlinable static var streamMinExponent: Int { -((1 << (Self.exponentBitCount &- 1)) &- 1) }
  @inlinable static var streamInfinitePower: Int { (1 << Self.exponentBitCount) &- 1 }

  // fast_float's round-to-even windows for Double/Float; other precisions conservatively decline
  // ambiguous halfways.
  @inlinable static var streamMinRoundToEven: Int {
    switch Self.significandBitCount {
    case 52: -4
    case 23: -17
    default: streamPow10MinExponent
    }
  }
  @inlinable static var streamMaxRoundToEven: Int {
    switch Self.significandBitCount {
    case 52: 23
    case 23: 10
    default: streamPow10MaxExponent
    }
  }

  // floor((1 - bias) * log10(2)): -308 / -38 / -5 for Double/Float/Float16.
  @inlinable static var streamSubnormalCutoff: Int {
    ((Self.streamMinExponent &+ 1) &* 19_728) >> 16
  }
}

@inlinable
@inline(__always)
func streamFloatFromParts<T: BinaryFloatingPoint>(
  negative: Bool, power: Int, mantissa: UInt64, as type: T.Type
) -> T {
  T(
    sign: negative ? .minus : .plus,
    exponentBitPattern: T.RawExponent(truncatingIfNeeded: power),
    significandBitPattern: T.RawSignificand(truncatingIfNeeded: mantissa)
  )
}

// MARK: - Kernel

// Second multiply runs only when the top product's `64 - (mantissa + 3)` unused bits are all ones
// (0x1FF for Double, 0x3F_FFFF_FFFF for Float).
@inlinable
@inline(__always)
package func streamPow10Product(
  _ exponent: Int, _ significand: UInt64, precisionMask: UInt64
) -> (high: UInt64, low: UInt64) {
  let index = 2 &* (exponent &- streamPow10MinExponent)
  // Static `.rodata` address; unsafe unwrap omits a null check.
  let table = stream_parsing_pow10_128().unsafelyUnwrapped
  let (firstHigh, firstLow) = significand.multipliedFullWidth(by: table[index])
  guard firstHigh & precisionMask == precisionMask else { return (firstHigh, firstLow) }
  let (secondHigh, _) = significand.multipliedFullWidth(by: table[index &+ 1])
  let (low, carried) = firstLow.addingReportingOverflow(secondHigh)
  return (carried ? firstHigh &+ 1 : firstHigh, low)
}

// floor(q * log2(10)) over the table's range; 63 accounts for the normalisation shift.
@inlinable
@inline(__always)
package func streamPowerOfTwoExponent(_ exponent: Int) -> Int {
  ((152_170 &+ 65_536) &* exponent) >> 16 &+ 63
}

// Forced inline: every caller is a conversion that is itself out of line, and as its own frame this
// was a third call per Canada lane.
@inlinable
@inline(__always)
func streamEiselLemire<T: BinaryFloatingPoint>(
  magnitude: UInt64, exponent: Int, negative: Bool, as type: T.Type
) -> T? {
  let mantissaBits = T.significandBitCount
  if magnitude == 0 { return negative ? -T.zero : T.zero }
  guard exponent >= streamPow10MinExponent, exponent <= streamPow10MaxExponent,
    mantissaBits >= 1, mantissaBits <= 63,
    T.exponentBitCount >= 2, T.exponentBitCount < Int.bitWidth - 16
  else { return nil }

  // Narrow kernel requires mantissa + 3 bits in one 64-bit word.
  if mantissaBits >= 62 {
    return streamEiselLemireWide(
      magnitude: magnitude, exponent: exponent, negative: negative, as: T.self
    )
  }

  let leadingZeros = magnitude.leadingZeroBitCount
  let normalized = magnitude << UInt64(leadingZeros)
  let product = streamPow10Product(
    exponent,
    normalized,
    precisionMask: UInt64.max >> UInt64(mantissaBits &+ 3)
  )
  guard product.low != UInt64.max else { return nil }

  let upperBit = Int(product.high >> 63)
  var mantissa = product.high >> UInt64(upperBit &+ (64 &- mantissaBits &- 3))

  // Guard keeps subnormal power math off normal exponents' dependency chain (recovered half of a
  // 2% Canada regression; out of line was worse). See PROGRESSION.md, "Follow-up: the Eisel-Lemire
  // table covers all of `Double`".
  if exponent <= T.streamSubnormalCutoff {
    let subnormalPower2 =
      streamPowerOfTwoExponent(exponent) &+ upperBit &- leadingZeros &- T.streamMinExponent
    if subnormalPower2 <= 0 {
      guard -subnormalPower2 &+ 1 < 64 else { return negative ? -T.zero : T.zero }
      mantissa >>= UInt64(-subnormalPower2 &+ 1)
      mantissa &+= mantissa & 1
      mantissa >>= 1
      // Carrying out of subnormal lands on biased exponent 1 with the right low bits.
      let biased = mantissa < (1 << UInt64(mantissaBits)) ? 0 : 1
      return streamFloatFromParts(
        negative: negative, power: biased,
        mantissa: mantissa & ((1 << UInt64(mantissaBits)) &- 1), as: T.self
      )
    }
  }

  // Exact halfway case where only the low word separates round-up from round-down.
  if product.low <= 1, exponent >= T.streamMinRoundToEven, exponent <= T.streamMaxRoundToEven,
    mantissa & 3 == 1
  { return nil }

  mantissa &+= mantissa & 1
  mantissa >>= 1
  var power2 =
    streamPowerOfTwoExponent(exponent) &+ upperBit &- leadingZeros &- T.streamMinExponent
  if mantissa >= (1 << UInt64(mantissaBits &+ 1)) {
    mantissa >>= 1
    power2 &+= 1
  }
  guard power2 < T.streamInfinitePower else { return nil }
  mantissa &= ~(1 << UInt64(mantissaBits))
  return streamFloatFromParts(
    negative: negative, power: power2, mantissa: mantissa, as: T.self
  )
}

// MARK: - 63/64-bit precision

// Exact 64x128 -> 192-bit product needed to separate rounding at 63/64-bit precision (Float80).
@inlinable
@inline(__always)
package func streamPow10WideProduct(
  _ exponent: Int, _ significand: UInt64
) -> (high: UInt64, middle: UInt64, low: UInt64) {
  let index = 2 &* (exponent &- streamPow10MinExponent)
  let table = stream_parsing_pow10_128().unsafelyUnwrapped
  let (firstHigh, firstLow) = significand.multipliedFullWidth(by: table[index])
  let (secondHigh, secondLow) = significand.multipliedFullWidth(by: table[index &+ 1])
  let (middle, carried) = firstLow.addingReportingOverflow(secondHigh)
  return (carried ? firstHigh &+ 1 : firstHigh, middle, secondLow)
}

// Precondition: `shift` is 127, 128, or 129. Returns carry separately so rounding to 2^64 advances
// the exponent.
@inlinable
@inline(__always)
func streamRoundWideProduct(
  high: UInt64, middle: UInt64, low: UInt64, shift: Int
) -> (mantissa: UInt64, carried: Bool) {
  let mantissa: UInt64
  let roundBit: UInt64
  let sticky: Bool
  if shift == 127 {
    mantissa = (high << 1) | (middle >> 63)
    roundBit = (middle >> 62) & 1
    sticky = middle & ((1 << 62) &- 1) != 0 || low != 0
  } else if shift == 128 {
    mantissa = high
    roundBit = middle >> 63
    sticky = middle & (UInt64.max >> 1) != 0 || low != 0
  } else {
    mantissa = high >> 1
    roundBit = high & 1
    sticky = middle != 0 || low != 0
  }
  let rounded = mantissa.addingReportingOverflow(roundBit & ((sticky ? 1 : 0) | (mantissa & 1)))
  return (rounded.partialValue, rounded.overflow)
}

@inlinable
func streamEiselLemireWide<T: BinaryFloatingPoint>(
  magnitude: UInt64, exponent: Int, negative: Bool, as type: T.Type
) -> T? {
  let mantissaBits = T.significandBitCount
  let leadingZeros = magnitude.leadingZeroBitCount
  let normalized = magnitude << leadingZeros
  let product = streamPow10WideProduct(exponent, normalized)
  let upperBit = Int(product.high >> 63)
  var power2 =
    streamPowerOfTwoExponent(exponent) &+ upperBit &- leadingZeros &- T.streamMinExponent
  // Every Float80 result in the table is normal; other wide formats fall back for subnormals.
  guard power2 > 0 else { return nil }
  let shift = 190 &+ upperBit &- mantissaBits
  let rounded = streamRoundWideProduct(
    high: product.high, middle: product.middle, low: product.low, shift: shift
  )

  // Table rows bound `C <= power < C + 1`; accept only if both endpoints round identically (rows
  // 0...55 are exact since 5^55 fits in 128 bits).
  if exponent < 0 || exponent > 55 {
    let (upperLow, lowCarry) = product.low.addingReportingOverflow(normalized)
    let (upperMiddle, middleCarry) = product.middle.addingReportingOverflow(lowCarry ? 1 : 0)
    let (upperHigh, highCarry) = product.high.addingReportingOverflow(middleCarry ? 1 : 0)
    guard !highCarry else { return nil }
    let upperRounded = streamRoundWideProduct(
      high: upperHigh, middle: upperMiddle, low: upperLow, shift: shift
    )
    guard rounded == upperRounded else { return nil }
  }

  var mantissa = rounded.mantissa
  let implicitBit: UInt64 = 1 << mantissaBits
  if rounded.carried {
    mantissa = implicitBit
    power2 &+= 1
  } else if mantissaBits < 63, mantissa >= (implicitBit << 1) {
    mantissa >>= 1
    power2 &+= 1
  }
  guard power2 < T.streamInfinitePower else { return nil }
  return streamFloatFromParts(
    negative: negative, power: power2, mantissa: mantissa & (implicitBit &- 1), as: T.self
  )
}
