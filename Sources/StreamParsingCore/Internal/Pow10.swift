import StreamParsingShims

// Exact Double powers 10^0...10^22 in C `.rodata`; a Swift `[Double]` global adds an addressor,
// once-init, and bounds checks. See PROGRESSION.md, "The power-of-ten table".

@inlinable
@inline(__always)
var streamExactPow10Count: Int { Int(STREAM_PARSING_POW10_DOUBLE_COUNT) }

// Precondition: `0 <= exponent < streamExactPow10Count`. Unsafe unwrap omits a null check on the
// `.rodata` pointer.
@inlinable
@inline(__always)
func streamExactPow10(_ exponent: Int) -> Double {
  stream_parsing_pow10_double().unsafelyUnwrapped[exponent]
}

// Largest `k` with `10^k` exact and finite in `T` (clamped to table):
// `k <= (significandBitCount + 1) * log5(2)` (28225/65536) and `k <= emax * log10(2)` (19728/65536).
@inlinable
@inline(__always)
func streamMaxExactPow10<T: BinaryFloatingPoint>(_ type: T.Type) -> Int {
  // Decline extensible formats whose metadata overflows machine-word bounds.
  guard T.significandBitCount >= 1, T.significandBitCount < Int.max / 28_225 - 1,
    T.exponentBitCount >= 2, T.exponentBitCount < Int.bitWidth - 16
  else { return -1 }
  let byMantissa = ((T.significandBitCount &+ 1) &* 28225) >> 16
  // Explicit `Int`: inferred, the Embedded (wasm) toolchain typed this `Int128` and rejected `min`.
  let emax: Int = (1 << (T.exponentBitCount &- 1)) &- 1
  let byExponent = (emax &* 19728) >> 16
  return min(min(byMantissa, byExponent), streamExactPow10Count &- 1)
}

// Saturates for `Float80`, whose significand is as wide as the accumulator.
@inlinable
@inline(__always)
func streamMaxExactMagnitude<T: BinaryFloatingPoint>(_ type: T.Type) -> UInt64 {
  guard T.significandBitCount >= 1,
    T.exponentBitCount >= 2, T.exponentBitCount < Int.bitWidth - 16
  else { return 0 }
  let bias = (1 << (T.exponentBitCount &- 1)) &- 1
  // The exact integer limit must also be finite for formats with a narrow exponent.
  let bits = min(T.significandBitCount, bias &- 1) &+ 1
  return bits >= 64 ? UInt64.max : (1 << UInt64(bits))
}
