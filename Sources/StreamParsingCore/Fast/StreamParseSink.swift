// MARK: - NumberInfo

/// Pre-lexed JSON number representing `magnitude × 10^exponent` (negated if `.negative`).
public struct NumberInfo: Hashable, Sendable {
  /// All digits as an unsigned integer; invalid when `flags` contains `.overflowed` (>19 digits).
  public var magnitude: UInt64
  /// Base-10 exponent scaling `magnitude`, clamped to `Int16`.
  public var exponent: Int16
  /// Total integer and fraction digit count.
  public var digitCount: UInt16
  public var flags: Flags

  public struct Flags: OptionSet, Hashable, Sendable {
    public var rawValue: UInt16

    public init(rawValue: UInt16) {
      self.rawValue = rawValue
    }

    // Computed rather than stored: a `public static let` in another module is reached through an
    // addressor call, and `emitNumber` was making up to four of those per number.
    @inlinable public static var negative: Flags { Flags(rawValue: 1 << 0) }
    @inlinable public static var fraction: Flags { Flags(rawValue: 1 << 1) }
    @inlinable public static var exponent: Flags { Flags(rawValue: 1 << 2) }
    /// More than 19 digits; `magnitude` wrapped and must not be read.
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

/// Boundary and validation metadata for a span delivered to
/// ``StreamStringConvertible/streamAppend(utf8:info:)``.
///
/// Each string delivers one `.begin` and one `.end` call (possibly together or with empty spans);
/// repeated keys start a new `.begin` on the same value.
public struct StringInfo: Hashable, Sendable {
  public var flags: Flags

  public struct Flags: OptionSet, Hashable, Sendable {
    public var rawValue: UInt8

    public init(rawValue: UInt8) {
      self.rawValue = rawValue
    }

    // Computed for the reason `NumberInfo.Flags` gives.
    /// First span of a string.
    @inlinable public static var begin: Flags { Flags(rawValue: 1 << 0) }
    /// Last span of a string.
    @inlinable public static var end: Flags { Flags(rawValue: 1 << 1) }
    /// Bytes are guaranteed well-formed UTF-8 ending on scalar boundaries, so destinations may
    /// skip validation. Only set when the producer guarantees it (e.g., ``JSONParser``).
    @inlinable public static var validatedUTF8: Flags { Flags(rawValue: 1 << 2) }
  }

  @inlinable
  public init(flags: Flags = []) {
    self.flags = flags
  }

  /// Whether this span carries both `.begin` and `.end` (the entire string).
  @inlinable public var isWhole: Bool { self.flags.contains([.begin, .end]) }
}

// MARK: - StreamApplyResult

// Load-bearing raw values: `applied` must stay 0 (minimum) because `PartialSink.stringChunk` folds
// results with `max`.
@nonexhaustive
public enum StreamApplyResult: UInt8, Hashable, Sendable {
  case applied = 0
  /// The destination cannot hold this token kind.
  case unsupported = 1
  /// Bounded destination storage ran out of capacity.
  case capacityExceeded = 2
  /// A conversion strategy rejected the completed value.
  case conversionFailed = 3
}

// MARK: - StreamSinkFailure

public struct StreamSinkFailure: Error, Hashable, Sendable {
  public enum Reason: Hashable, Sendable {
    case typeMismatch
    case conversionFailed
    case depthExceeded
    /// Fixed-size array overflow or a custom string destination returning `.capacityExceeded`.
    case capacityExceeded
  }

  public var reason: Reason

  public init(reason: Reason) {
    self.reason = reason
  }
}

// MARK: - StreamContainerDisposition

/// Advisory hint returned by ``StreamParseSink/beginObject()`` and ``StreamParseSink/beginArray()``.
///
/// Producers that cannot skip may still deliver the interior, so sinks returning ``skip`` must
/// tolerate interior tokens.
@nonexhaustive
public enum StreamContainerDisposition: UInt8, Hashable, Sendable {
  /// Deliver the subtree token by token.
  case stream = 0
  /// Skip the interior and emit only the matching close call.
  ///
  /// Skipped interiors are validated structurally (brackets, string termination, UTF-8, depth),
  /// not for number grammar, escapes, or separators.
  case skip = 1
}

// MARK: - StreamParseSink

/// Receives tokens from an incremental parser.
///
/// Every `Span<UInt8>` borrows parser memory, is invalid after the call returns, and ends on a
/// UTF-8 boundary. Sinks report errors via ``streamFailure`` without clearing it on later tokens.
public protocol StreamParseSink: ~Copyable {

  // Disposition is deliberately not defaulted: a defaulted returning requirement silently shadows
  // a conformer's `Void` method.
  mutating func beginObject() -> StreamContainerDisposition
  mutating func endObject()
  mutating func beginArray() -> StreamContainerDisposition
  mutating func endArray()

  /// Delivers a complete, unescaped, valid UTF-8 object key.
  mutating func key(_ bytes: Span<UInt8>)

  /// Delivers a string as `stringBegin`, zero or more valid UTF-8 `stringChunk` calls, and
  /// `stringEnd`; chunk boundaries are arbitrary.
  mutating func stringBegin()
  mutating func stringChunk(_ bytes: Span<UInt8>)
  mutating func stringEnd()

  /// Fast path for a complete, escape-free string; defaults to `stringBegin`/`stringChunk`/`stringEnd`.
  mutating func string(_ bytes: Span<UInt8>)

  /// Delivers a complete number token with its pre-lexed ``NumberInfo``.
  mutating func number(_ bytes: Span<UInt8>, info: NumberInfo)

  mutating func boolean(_ value: Bool)
  mutating func null()

  /// Called before borrowed input memory becomes invalid (end of each parse call and finish).
  mutating func commit()

  var streamFailure: StreamSinkFailure? { get }
}

extension StreamParseSink where Self: ~Copyable {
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
