// MARK: - NumberInfo

/// A number token, lexed once so a destination does not rescan it.
///
/// The value is `magnitude × 10^exponent`, negative when `flags` contains `.negative`. `1.25e3` is
/// a magnitude of 125 and an exponent of 1: the written exponent less the count of fraction digits.
public struct NumberInfo: Hashable, Sendable {
  /// The token's digits, integer and fraction together, read as one integer.
  ///
  /// Meaningless when `flags` contains `.overflowed`: more than nineteen digits do not fit, and the
  /// accumulator wrapped. Convert from the token's bytes instead.
  public var magnitude: UInt64
  /// The power of ten `magnitude` is scaled by, clamped to `Int16`.
  public var exponent: Int16
  /// How many digits the token has, integer and fraction together.
  public var digitCount: UInt16
  /// What the token carries beyond its digits.
  public var flags: Flags

  public struct Flags: OptionSet, Hashable, Sendable {
    public var rawValue: UInt16

    public init(rawValue: UInt16) {
      self.rawValue = rawValue
    }

    // Computed rather than stored, so a client module's `flags.insert(.negative)` is an
    // immediate and not a call: a `public static let` in another module is reached through an
    // addressor, and `emitNumber` was making up to four of those calls per number.
    /// The token begins with `-`.
    @inlinable public static var negative: Flags { Flags(rawValue: 1 << 0) }
    /// The token has a fraction part.
    @inlinable public static var fraction: Flags { Flags(rawValue: 1 << 1) }
    /// The token has an exponent part.
    @inlinable public static var exponent: Flags { Flags(rawValue: 1 << 2) }
    /// More than nineteen digits: `magnitude` wrapped and must not be used.
    @inlinable public static var overflowed: Flags { Flags(rawValue: 1 << 3) }
  }

  public init(
    magnitude: UInt64 = 0,
    exponent: Int16 = 0,
    digitCount: UInt16 = 0,
    flags: Flags = []
  ) {
    self.magnitude = magnitude
    self.exponent = exponent
    self.digitCount = digitCount
    self.flags = flags
  }
}

// MARK: - StringInfo

/// Where a span delivered to ``StreamStringConvertible/streamAppend(utf8:info:)`` sits in its
/// string.
///
/// Each string brings exactly one call carrying `.begin` and exactly one carrying `.end`, either of
/// which may also carry bytes, or carry none: a string the parser holds whole arrives as one call
/// with both. The calls between carry neither, and where they split the string means nothing. A
/// repeated key writes a second string into the same value, so a value can see `.end`, then
/// `.begin` again.
public struct StringInfo: Hashable, Sendable {
  /// What the call carries beyond its bytes.
  public var flags: Flags

  public struct Flags: OptionSet, Hashable, Sendable {
    public var rawValue: UInt8

    public init(rawValue: UInt8) {
      self.rawValue = rawValue
    }

    // Computed rather than stored, as `NumberInfo.Flags`: an immediate in a client module, not an
    // addressor call.
    /// The string's opening quote: the first call for this string.
    @inlinable public static var begin: Flags { Flags(rawValue: 1 << 0) }
    /// The string's closing quote: the last call for this string.
    @inlinable public static var end: Flags { Flags(rawValue: 1 << 1) }
    /// The bytes are well-formed UTF-8 on their own: the parser validated them, and the span
    /// neither starts nor ends inside a scalar. A destination may then skip validating them.
    ///
    /// Set only by a sink whose producer guarantees it, as ``PartialsStream`` does for
    /// ``JSONParser``. A call without it can carry anything.
    @inlinable public static var validatedUTF8: Flags { Flags(rawValue: 1 << 2) }
  }

  @inlinable
  public init(flags: Flags = []) {
    self.flags = flags
  }

  /// Whether this call is the whole string: it both opens and closes it.
  @inlinable public var isWhole: Bool { self.flags.contains([.begin, .end]) }
}

// MARK: - StreamApplyResult

// What a destination did with a token; non-exhaustive, so a rejection kind can be added later. The
// raw values are load-bearing: `applied` must be zero and the minimum, since the string path folds
// chunk results with `max` rather than a branch (measured: a branch per chunk cost Twitter
// discarding 8.7%). A new case takes the next integer.
@nonexhaustive
public enum StreamApplyResult: UInt8, Hashable, Sendable {
  /// The destination took the token.
  case applied = 0
  /// The destination cannot hold this kind of token at all.
  case unsupported = 1
  /// The destination holds this kind of token but has no room left for it.
  case capacityExceeded = 2
  /// A completed source value was rejected by its conversion strategy.
  case conversionFailed = 3
}

// MARK: - StreamSinkFailure

public struct StreamSinkFailure: Error, Hashable, Sendable {
  public enum Reason: Hashable, Sendable {
    case typeMismatch
    case conversionFailed
    case depthExceeded
    /// Bounded storage overflowed: a fixed-size array given more elements than it declares, or a
    /// custom string destination that answered `.capacityExceeded`.
    case capacityExceeded
  }

  public var reason: Reason

  public init(reason: Reason) {
    self.reason = reason
  }
}

// MARK: - StreamContainerDisposition

/// A sink's answer to a container opening: how it wants the subtree delivered.
///
/// Returned from ``StreamParseSink/beginObject()`` and ``StreamParseSink/beginArray()``. The
/// answer is *advisory*: a deliverer that cannot skip, such as one replaying recorded tokens,
/// delivers the interior anyway, so a sink answering ``skip`` must still handle it. When the parser
/// honors it, the interior runs at structural-scan speed with no sink calls. Non-exhaustive, so a
/// byte-delivering case can be added later.
@nonexhaustive
public enum StreamContainerDisposition: UInt8, Hashable, Sendable {
  /// Parse and deliver the subtree token by token: the normal path.
  case stream = 0
  /// The sink has no use for the subtree's interior: the parser skips to the matching close and
  /// delivers only the matching `endObject`/`endArray` call.
  ///
  /// A skipped interior is validated *structurally*: brackets match by kind, strings terminate
  /// (control bytes and invalid UTF-8 still rejected) and the depth cap holds, but number grammar,
  /// escape selectors and comma/colon placement are not checked, so a malformed interior a
  /// streaming sink would reject can pass under a skipping one.
  case skip = 1
}

// MARK: - StreamParseSink

/// Receives the parser's tokens, one call per token at the lex points (inlined into the parse
/// loop when specialized). Every span borrows the parser's input or buffer, is invalid once the
/// call returns, has no readable padding, and ends on a UTF-8 boundary; a key is always whole, and
/// a number is one call carrying the token and its parsed info.
///
/// The container opens return an advisory ``StreamContainerDisposition``. Nothing else throws or
/// returns: a sink records its failure, which the parser polls through ``streamFailure`` at token
/// boundaries and reports at the provoking token. Once recorded, later tokens must not clear it.
public protocol StreamParseSink: ~Copyable {

  // Structure. The disposition is deliberately not defaulted: a defaulted returning requirement
  // silently shadows a conformer's `Void` implementation. Answer `.stream` when in doubt; after a
  // `.skip` the interior may still arrive, but the matching end call always does.
  mutating func beginObject() -> StreamContainerDisposition
  mutating func endObject()
  mutating func beginArray() -> StreamContainerDisposition
  mutating func endArray()

  /// An object member's key, always whole: unescaped, validated UTF-8.
  mutating func key(_ bytes: Span<UInt8>)

  /// The fallback string form: a value cut by a chunk boundary or carrying escapes arrives as
  /// `stringBegin`, chunks, `stringEnd`. Mandatory for correctness on chunked input.
  ///
  /// ``JSONParser`` validates every byte of a string value before delivering it, and each span it
  /// delivers is well-formed UTF-8 on its own, here and in ``string(_:)``.
  ///
  /// Chunk boundaries carry no meaning. Content before a value's first escape is a zero-copy
  /// borrow of the input; from the first escape on, decoded escapes and the runs between them are
  /// coalesced and delivered per buffer-full (a run at least a buffer long still goes in place, and
  /// an escape straddling a parse call's end arrives as its own chunk).
  mutating func stringBegin()
  mutating func stringChunk(_ bytes: Span<UInt8>)
  mutating func stringEnd()

  /// The common string: complete in the chunk and escape-free, a zero-copy borrow of the input
  /// delivered as one call. Defaulted through the chunked triple, so a minimal sink implements
  /// nothing extra and an optimized one overrides exactly the hot form.
  mutating func string(_ bytes: Span<UInt8>)

  /// One call per number: the whole token and its parsed form.
  mutating func number(_ bytes: Span<UInt8>, info: NumberInfo)

  mutating func boolean(_ value: Bool)
  mutating func null()

  /// Called when memory the sink's spans borrowed is about to become invalid: at the end of each
  /// parse call and at finish. A sink that deferred work referencing borrowed bytes must complete
  /// it now; when and how much to buffer stays its business. Defaulted to a no-op.
  mutating func commit()

  var streamFailure: StreamSinkFailure? { get }
}

extension StreamParseSink where Self: ~Copyable {
  /// A whole string is the chunked triple with the middle skipped when empty. `stringBegin`
  /// settles whether the destination accepts strings at all, so the failure check between it
  /// and the chunk keeps a refusal at the opening quote from feeding bytes anyway.
  @inlinable
  public mutating func string(_ bytes: Span<UInt8>) {
    self.stringBegin()
    if self.streamFailure != nil { return }
    if bytes.count > 0 { self.stringChunk(bytes) }
    self.stringEnd()
  }

  @inlinable
  public mutating func commit() {}
}
