// MARK: - Collection conversions
//
// `Array`, `Dictionary` and `Optional` ask only their element *type* how to parse, so a member's
// strategy cannot reach through them. These three are strategies themselves, which lets one be
// written for `[Date]` without a second protocol and without the macro reading the member's type.
//
// The members are inlinable so a client's concrete `Element` specialises the collecting loop.

/// Converts each element of a JSON array with `Element`, as an array of the converted values.
///
/// Usually spelled through the alias on the element's strategy:
///
/// ```swift
/// @StreamParseableMember(completedConversion: ISO8601Date.Array.self)
/// var history: [Date] = []
/// ```
///
/// Each element converts when it closes, so while the array streams in, the completed elements'
/// values are already readable from the partial's `source`; the array's own `value` is cached when
/// the array closes.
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

/// Converts each value of a JSON object with `Element`, as a dictionary of the converted values.
///
/// Usually spelled through the alias on the value's strategy:
///
/// ```swift
/// @StreamParseableMember(completedConversion: UnixSecondsDate.Dictionary.self)
/// var lastSeen: [String: Date] = [:]
/// ```
///
/// Each value converts when it closes; the dictionary's own `value` is cached when the object
/// closes.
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
    // Sorted, as `Dictionary.streamPartialValue` is: the order is stable, not the document's.
    var source = Source()
    for key in value.keys.sorted() {
      source.updateValue(ConvertedPartial<Element>(value: value[key]!), forKey: key)
    }
    return source
  }
}

/// Converts a JSON value with `Wrapped`, or a `null` to `nil`.
///
/// A converted member declared optional already takes a `null` as `nil`, so this is for a
/// position the macro does not see, an element:
///
/// ```swift
/// @StreamParseableMember(completedConversion: ISO8601Date.Optional.Array.self)
/// var checkpoints: [Date?] = []
/// ```
///
/// On an optional member it would describe `Date??`, and the member's type rejects it.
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

// The cost of the names: inside a conforming type's own body, a bare `Array`, `Dictionary` or
// `Optional` with no generic arguments names the alias, so `Array(repeating:count:)` does not
// compile. `[T]`, `T?`, `Array<T>` and `Swift.Array` still mean the standard library's.
extension StreamCompletedValueConversion {
  /// This strategy applied to each element of an array: ``StreamArrayConversion``.
  public typealias Array = StreamArrayConversion<Self>

  /// This strategy applied to each value of an object: ``StreamDictionaryConversion``.
  public typealias Dictionary = StreamDictionaryConversion<Self>

  /// This strategy, or `nil` for a `null`: ``StreamOptionalConversion``.
  public typealias Optional = StreamOptionalConversion<Self>
}

// MARK: - Collecting an element

extension ConvertedPartial {
  // An element without a value was not completed by the parser (a source rebuilt by hand), so it
  // converts here. One whose conversion already failed rethrows that failure rather than repeating
  // it.
  @inlinable
  func _streamCompletedValue() throws(Strategy.ConversionError) -> Strategy.Value {
    if let value = self.value { return value }
    if let conversionError = self.conversionError { throw conversionError }
    return try Strategy.value(fromCompletedSource: self.source)
  }
}
