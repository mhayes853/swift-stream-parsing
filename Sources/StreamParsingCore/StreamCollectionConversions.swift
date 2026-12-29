// MARK: - Collection conversions

// Strategies for `Array`/`Dictionary`/`Optional` so element conversions compose without macro type
// inspection; `@inlinable` so clients specialize element loops.

/// Applies `Element` to each JSON array element as it closes (usually spelled `Element.Array`).
///
/// ```swift
/// @StreamParseableMember(completedConversion: ISO8601Date.Array.self)
/// var history: [Date] = []
/// ```
public enum StreamArrayConversion<Element: StreamCompletedValueConversion>:
  StreamCompletedValueConversion
{
  public typealias Source = StreamArray<ConvertedPartial<Element>>
  public typealias Value = [Element.Value]
  public typealias ConversionError = Element.ConversionError

  @inlinable
  public static func convertToValue(
    _ source: borrowing Source.View
  ) throws(Element.ConversionError) -> [Element.Value] {
    let elements = source.value
    var values = [Element.Value]()
    values.reserveCapacity(elements.count)
    for element in elements {
      values.append(try element._streamCompletedValue())
    }
    return values
  }

  @inlinable
  public static func convertFromValue(_ value: [Element.Value]) -> Source {
    StreamArray(value.lazy.map { ConvertedPartial<Element>(value: $0) })
  }
}

/// Applies `Element` to each JSON object value as it closes (usually spelled `Element.Dictionary`).
///
/// ```swift
/// @StreamParseableMember(completedConversion: UnixSecondsDate.Dictionary.self)
/// var lastSeen: [String: Date] = [:]
/// ```
public enum StreamDictionaryConversion<Element: StreamCompletedValueConversion>:
  StreamCompletedValueConversion
{
  public typealias Source = StreamDictionary<ConvertedPartial<Element>>
  public typealias Value = [String: Element.Value]
  public typealias ConversionError = Element.ConversionError

  @inlinable
  public static func convertToValue(
    _ source: borrowing Source.View
  ) throws(Element.ConversionError) -> [String: Element.Value] {
    let entries = source.value
    var values = [String: Element.Value](minimumCapacity: entries.count)
    for (key, element) in entries {
      values[key] = try element._streamCompletedValue()
    }
    return values
  }

  @inlinable
  public static func convertFromValue(_ value: [String: Element.Value]) -> Source {
    // Sorted like `Dictionary.streamPartialValue` for deterministic order.
    var source = Source()
    for key in value.keys.sorted() {
      source.updateValue(ConvertedPartial<Element>(value: value[key]!), forKey: key)
    }
    return source
  }
}

/// Applies `Wrapped` or converts `null` to `nil`, for nested collection elements (e.g. `Element.Optional.Array`).
///
/// ```swift
/// @StreamParseableMember(completedConversion: ISO8601Date.Optional.Array.self)
/// var checkpoints: [Date?] = []
/// ```
public enum StreamOptionalConversion<Wrapped: StreamCompletedValueConversion>:
  StreamCompletedValueConversion
{
  public typealias Source = ConvertedPartial<Wrapped>?
  public typealias Value = Wrapped.Value?
  public typealias ConversionError = Wrapped.ConversionError

  @inlinable
  public static func convertToValue(
    _ source: borrowing Source.View
  ) throws(Wrapped.ConversionError) -> Wrapped.Value? {
    guard let wrapped = source.value else { return nil }
    return try wrapped._streamCompletedValue()
  }

  @inlinable
  public static func convertFromValue(_ value: Wrapped.Value?) -> Source {
    value.map { ConvertedPartial<Wrapped>(value: $0) }
  }
}

// MARK: - Spelling a collection on its element's strategy

// Inside conforming types, bare `Array`/`Dictionary`/`Optional` resolve to these aliases; use
// `[T]`, `T?`, `Array<T>`, or `Swift.Array`.
extension StreamCompletedValueConversion {
  /// Shorthand for ``StreamArrayConversion``.
  public typealias Array = StreamArrayConversion<Self>

  /// Shorthand for ``StreamDictionaryConversion``.
  public typealias Dictionary = StreamDictionaryConversion<Self>

  /// Shorthand for ``StreamOptionalConversion``.
  public typealias Optional = StreamOptionalConversion<Self>
}

// MARK: - Collecting an element

extension ConvertedPartial {
  // Handles uncompleted sources (rebuilt by hand) and rethrows cached conversion failures.
  @inlinable
  func _streamCompletedValue() throws(Strategy.ConversionError) -> Strategy.Value {
    if let value = self.value { return value }
    if let conversionError = self.conversionError { throw conversionError }
    return try Strategy.value(fromCompletedSource: self.source)
  }
}
