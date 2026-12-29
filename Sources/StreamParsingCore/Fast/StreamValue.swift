// String and container cases are `indirect` to break the recursive inline `pending` layout. Boxed
// payloads have no stable address, so strings are moved out to append and containers build in
// `PartialSink`.

/// Dynamically typed JSON value that updates incrementally mid-stream.
///
/// ```swift
/// @StreamParseable
/// struct ToolCall {
///   var name: String
///   var arguments: StreamValue
/// }
/// ```
///
/// Integers fitting `Int` without fraction/exponent parse as ``int(_:)``; all other numbers parse
/// as ``double(_:)`` (rounding large integers). Unreceived object values read as ``null``,
/// repeated keys keep the last value, and equality distinguishes `.int`/`.double` and key order.
public enum StreamValue {
  case null
  case bool(Bool)
  case int(Int)
  case double(Double)
  indirect case string(StreamString)
  indirect case array(StreamArray<StreamValue>)
  indirect case object(StreamDictionary<StreamValue>)
}

extension StreamValue: Hashable, Sendable {}

// MARK: - Reading

extension StreamValue {
  /// Member for `key`, or `nil` if not an object or absent.
  public subscript(key: String) -> StreamValue? {
    guard case .object(let members) = self else { return nil }
    return members[key]
  }

  /// Element at `index`, or `nil` if not an array or out of bounds.
  public subscript(index: Int) -> StreamValue? {
    guard case .array(let elements) = self, index >= 0, index < elements.count else { return nil }
    return elements[index]
  }

  /// Whether this is ``null`` (including an object member whose value has not arrived).
  public var isNull: Bool {
    if case .null = self { return true }
    return false
  }

  @usableFromInline
  @inline(__always)
  var isTrivial: Bool {
    switch self {
    case .null, .bool, .int, .double: return true
    case .string, .array, .object: return false
    }
  }

  public var boolValue: Bool? {
    if case .bool(let value) = self { return value }
    return nil
  }

  /// The ``int(_:)`` payload, or `nil` for any other case (including ``double(_:)``).
  public var intValue: Int? {
    if case .int(let value) = self { return value }
    return nil
  }

  /// The ``double(_:)`` payload or ``int(_:)`` converted to `Double` (rounding past 2^53), or `nil`.
  public var doubleValue: Double? {
    switch self {
    case .double(let value): value
    case .int(let value): Double(value)
    default: nil
    }
  }

  public var stringValue: StreamString? {
    if case .string(let value) = self { return value }
    return nil
  }

  public var arrayValue: StreamArray<StreamValue>? {
    if case .array(let value) = self { return value }
    return nil
  }

  public var objectValue: StreamDictionary<StreamValue>? {
    if case .object(let value) = self { return value }
    return nil
  }
}

// MARK: - Literals

extension StreamValue: ExpressibleByNilLiteral {
  public init(nilLiteral: ()) { self = .null }
}

extension StreamValue: ExpressibleByBooleanLiteral {
  public init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension StreamValue: ExpressibleByIntegerLiteral {
  public init(integerLiteral value: Int) { self = .int(value) }
}

extension StreamValue: ExpressibleByFloatLiteral {
  public init(floatLiteral value: Double) { self = .double(value) }
}

extension StreamValue: ExpressibleByStringLiteral {
  public init(stringLiteral value: String) { self = .string(StreamString(value)) }
}

extension StreamValue: ExpressibleByArrayLiteral {
  public init(arrayLiteral elements: StreamValue...) { self = .array(StreamArray(elements)) }
}

// A repeated key keeps the last value, as a `StreamDictionary` literal does.
extension StreamValue: ExpressibleByDictionaryLiteral {
  public init(dictionaryLiteral elements: (String, StreamValue)...) {
    var members = StreamDictionary<StreamValue>()
    for (key, value) in elements { members.updateValue(value, forKey: key) }
    self = .object(members)
  }
}

#if !hasFeature(Embedded)
  // Debug display only; string quoting uses Swift's `debugDescription`, so output is not valid JSON.
  extension StreamValue: CustomStringConvertible {
    public var description: String {
      switch self {
      case .null: return "null"
      case .bool(let value): return value ? "true" : "false"
      case .int(let value): return String(value)
      case .double(let value): return String(value)
      case .string(let value): return String(value).debugDescription
      case .array(let elements):
        return "[" + elements.map(\.description).joined(separator: ", ") + "]"
      case .object(let members):
        return "{"
          + members.map { "\($0.key.debugDescription): \($0.value.description)" }
          .joined(separator: ", ")
          + "}"
      }
    }
  }

  extension StreamValue: Encodable {
    public func encode(to encoder: any Encoder) throws {
      var container = encoder.singleValueContainer()
      switch self {
      case .null: try container.encodeNil()
      case .bool(let value): try container.encode(value)
      case .int(let value): try container.encode(value)
      case .double(let value): try container.encode(value)
      case .string(let value): try container.encode(value)
      case .array(let elements): try container.encode(elements)
      case .object(let members): try container.encode(members)
      }
    }
  }

  // Decode order prevents widening (`Bool` before `Int` before `Double`).
  extension StreamValue: Decodable {
    public init(from decoder: any Decoder) throws {
      let container = try decoder.singleValueContainer()
      if container.decodeNil() {
        self = .null
      } else if let value = try? container.decode(Bool.self) {
        self = .bool(value)
      } else if let value = try? container.decode(Int.self) {
        self = .int(value)
      } else if let value = try? container.decode(Double.self) {
        self = .double(value)
      } else if let value = try? container.decode(StreamString.self) {
        self = .string(value)
      } else if let value = try? container.decode(StreamArray<StreamValue>.self) {
        self = .array(value)
      } else {
        self = .object(try container.decode(StreamDictionary<StreamValue>.self))
      }
    }
  }
#endif

// MARK: - Parsing

extension StreamValue: StreamInitializable {
  public static func streamInitialValue() -> Self { .null }
}

extension StreamValue: StreamNullable {
  public static func streamNullValue() -> Self { .null }
}

// `StreamContainerPartial` so `_streamSchema(for:)` describes a `[StreamValue]` member's elements
// by this schema rather than by the catch-all that rejects every token.
extension StreamValue: StreamPartial, StreamContainerPartial {
  public static var streamSchema: StreamSchema { _streamValueSchema }

  // Copying a value is at most one retain, and a payload inside an `indirect` box has no address
  // to project a narrower view from, so the whole-value view is the only one there is.
  public typealias View = StreamPointerView<StreamValue>
}

extension StreamValue: StreamParseable {
  public typealias Partial = Self
}

extension StreamValue {
  // Outlined so the old `indirect` box releases on return, restoring tail uniqueness for in-place
  // appends.
  @inline(never)
  static func takeString(_ value: UnsafeMutablePointer<StreamValue>) -> StreamString {
    let taken = value.move()
    value.initialize(to: .null)
    if case .string(let string) = taken { return string }
    return StreamString()
  }

  // The opening call starts a fresh string, so a repeated key replaces. With no bytes it takes the
  // shared empty string: a retain, where a box of its own would be freed by the first chunk.
  static func applyString(
    _ storage: UnsafeMutableRawPointer, _ bytes: Span<UInt8>, _ info: StringInfo
  ) -> StreamApplyResult {
    let value = storage.assumingMemoryBound(to: StreamValue.self)
    if info.flags.contains(.begin) {
      guard bytes.count > 0 else {
        value.pointee = _streamValueEmptyString
        return .applied
      }
      var string = StreamString()
      if info.flags.contains(.end) {
        string.appendWhole(utf8: bytes)
        value.pointee = .string(consume string)
        return .applied
      }
      let result = string.streamAppend(utf8: bytes, info: info)
      value.pointee = .string(consume string)
      return result
    }
    guard bytes.count > 0 else { return .applied }
    var string = Self.takeString(value)
    let result = string.streamAppend(utf8: bytes, info: info)
    value.pointee = .string(consume string)
    return result
  }

  // `streamParseIntExact` declines an accumulator that overflowed, and rightly: more than nineteen
  // digits fit no `Int`.
  static func applyNumber(
    _ storage: UnsafeMutableRawPointer, _ bytes: Span<UInt8>, _ info: NumberInfo
  ) -> StreamApplyResult {
    let value = storage.assumingMemoryBound(to: StreamValue.self)
    if let int = streamParseIntExact(info) {
      value.pointee = .int(int)
      return .applied
    }
    guard let double = streamParseDoubleInline(bytes, info: info) else { return .unsupported }
    value.pointee = .double(double)
    return .applied
  }
}

@usableFromInline
let _streamValueSchema = StreamSchema(
  shape: .scalar,
  applyString: { storage, _, bytes, info in StreamValue.applyString(storage, bytes, info) },
  applyNumber: { storage, _, bytes, info in StreamValue.applyNumber(storage, bytes, info) },
  applyBoolean: { storage, _, value in
    storage.assumingMemoryBound(to: StreamValue.self).pointee = .bool(value)
    return .applied
  },
  applyNull: { storage, _ in
    storage.assumingMemoryBound(to: StreamValue.self).pointee = .null
    return .applied
  },
  leafRoute: .valueStreamValue,
  dynamicValue: true
)

// Globals, not reached from `_streamValueSchema`: the graph is a cycle and a frame borrows its
// schema, so something immortal has to own each. The sink reads the bits, so a container open
// retains nothing.
let _streamValueArraySchema = _streamArraySchema(StreamValue.self, element: _streamValueSchema)
let _streamValueObjectSchema = _streamDictionarySchema(
  StreamValue.self, value: _streamValueSchema
)
nonisolated(unsafe) let _streamValueArraySchemaBits = UnsafeRawPointer(
  Unmanaged.passUnretained(_streamValueArraySchema).toOpaque()
)
nonisolated(unsafe) let _streamValueObjectSchemaBits = UnsafeRawPointer(
  Unmanaged.passUnretained(_streamValueObjectSchema).toOpaque()
)

let _streamValueEmptyString = StreamValue.string(StreamString())
let _streamValueEmptyArray = StreamValue.array(StreamArray<StreamValue>())
let _streamValueEmptyObject = StreamValue.object(StreamDictionary<StreamValue>())
