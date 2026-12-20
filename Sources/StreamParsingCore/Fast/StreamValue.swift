// A value whose shape the document decides. Every other partial tells the sink what to expect
// through its schema's shape; this one accepts whichever token arrives, so it stands where the
// shape is not known when the code is written: a tool call's arguments, a metadata blob, a whole
// document read without a model.
//
// It is an enum, and an enum has no address to parse into: the string and container cases are
// `indirect` (both containers hold their open element inline, so the type would otherwise contain
// itself), which puts each payload in a box the compiler owns. Scalars are assigned whole. A
// string is taken out of its box, appended to and put back per call. A container is built beside
// the value and written back when it closes and at the end of every parse call; that half is
// `PartialSink`'s, under "Dynamic values".

/// A value of any JSON shape, readable while it is still arriving.
///
/// Use it where a document's shape is not known in advance, as a root or as a member of a
/// `@StreamParseable` type:
///
/// ```swift
/// @StreamParseable
/// struct ToolCall {
///   var name: String
///   var arguments: StreamValue
/// }
/// ```
///
/// A `StreamValue` is its own partial, like the streaming collections its cases hold. Mid-stream it
/// reads as the document so far:
///
/// - A string holds the bytes received, and an array or object the members received.
/// - An object member whose key has arrived and whose value has not is ``null``.
/// - A number appears once its token ends.
///
/// A number with no fraction or exponent that fits `Int` is ``int(_:)``; every other number is
/// ``double(_:)``, including an integer too large for `Int`, which rounds. Equality is the cases'
/// own: `.int(1)` and `.double(1)` differ, and two objects are equal only with their members in
/// the same order, as ``StreamDictionary`` compares.
///
/// Each occurrence of a value replaces the one before it: where a document repeats a key, the last
/// value is the one kept.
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
  /// The member under `key`, or `nil` when this is not an object or has no such key.
  public subscript(key: String) -> StreamValue? {
    guard case .object(let members) = self else { return nil }
    return members[key]
  }

  /// The element at `index`, or `nil` when this is not an array or `index` is out of bounds.
  public subscript(index: Int) -> StreamValue? {
    guard case .array(let elements) = self, index >= 0, index < elements.count else { return nil }
    return elements[index]
  }

  /// Whether this is ``null``. An object member whose value has not arrived reads as `null` too.
  public var isNull: Bool {
    if case .null = self { return true }
    return false
  }

  // Whether this case carries no heap reference (the four inline scalar cases).
  @usableFromInline
  @inline(__always)
  var isTrivial: Bool {
    switch self {
    case .null, .bool, .int, .double: return true
    case .string, .array, .object: return false
    }
  }

  /// The payload of ``bool(_:)``, or `nil` for any other case.
  public var boolValue: Bool? {
    if case .bool(let value) = self { return value }
    return nil
  }

  /// The payload of ``int(_:)``, or `nil` for any other case, ``double(_:)`` included.
  public var intValue: Int? {
    if case .int(let value) = self { return value }
    return nil
  }

  /// The payload of ``double(_:)``, or an ``int(_:)`` converted to `Double`; `nil` for any other
  /// case. An integer past 2^53 rounds.
  public var doubleValue: Double? {
    switch self {
    case .double(let value): value
    case .int(let value): Double(value)
    default: nil
    }
  }

  /// The payload of ``string(_:)``, or `nil` for any other case. Mid-stream this is the string
  /// received so far.
  public var stringValue: StreamString? {
    if case .string(let value) = self { return value }
    return nil
  }

  /// The payload of ``array(_:)``, or `nil` for any other case.
  public var arrayValue: StreamArray<StreamValue>? {
    if case .array(let value) = self { return value }
    return nil
  }

  /// The payload of ``object(_:)``, or `nil` for any other case.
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
  // For reading in a log or a debugger. It follows JSON's layout, but strings are quoted by
  // `String.debugDescription`, whose escapes are Swift's, so the text is not promised to be JSON.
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

  // The value it stands for, with no case names: `.int(1)` encodes as `1`.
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

  // Tried in the order that keeps a decoder from widening: `Bool` before the numbers, `Int` before
  // `Double`. Object members insert sorted, as `StreamDictionary` decodes them.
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
  // The string at `value`, moved out, leaving `null` behind. Returning is what ends the old
  // value's lifetime: its box is released before the caller appends, so the string's tail is
  // unique again and the append is in place -- unless a snapshot still holds the box, in which
  // case the append copies the tail, as it does for any shared `StreamString`.
  @inline(never)
  static func takeString(_ value: UnsafeMutablePointer<StreamValue>) -> StreamString {
    let taken = value.move()
    value.initialize(to: .null)
    if case .string(let string) = taken { return string }
    return StreamString()
  }

  // Every call of a string. The opening call starts a fresh string, so a repeated key replaces;
  // a call carrying bytes re-boxes the string with them appended; the closing call has nothing
  // left to do. An opening call with no bytes takes the shared empty string: a retain, where a
  // box of its own would be freed by the first chunk.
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

  // `Int` when the token is a plain integer that fits. `streamParseIntExact` declines an
  // accumulator that overflowed, and rightly: more than nineteen digits fit no `Int`. Everything
  // it declines is a `Double`, or out of `Double`'s range, which is the one number refused.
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

// One schema for every `StreamValue`, wherever it stands. `.scalar`, so the four scalar tokens
// arrive through the closures like any scalar's; `dynamicValue` is what lets a container in.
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

// The schemas the sink pushes over an open container of a `StreamValue`. Globals, and not
// reached from `_streamValueSchema`, because the graph is a cycle -- a value holds an array of
// values -- and a frame borrows its schema, so something immortal has to own each. The sink
// reads the bits, as it does `ignoredStreamSchemaBits`, so a container open retains nothing.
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
