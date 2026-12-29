/// A value that can expose the partial parsing state consumed from a stream.
///
/// You typically do not conform to ``StreamParseable`` directly; instead add the
/// `@StreamParseable` macro to your struct and let it synthesize the conformance.
public protocol StreamParseable {
  /// The partial representation exposed during parsing.
  ///
  /// Defaults to `Self`, for scalars whose partial is the value itself; the `where Partial == Self`
  /// extension below supplies all three members.
  associatedtype Partial: StreamPartial = Self

  /// The partial state that corresponds to the type’s incremental parsing representation.
  var streamPartialValue: Partial { get }

  /// The strict inverse of ``streamPartialValue``: `nil` when the partial is not complete
  /// enough to describe a whole value.
  ///
  /// A member the stream never produced fails, as does one the type cannot represent (a raw value
  /// outside an enum's cases). A member the type declares optional converts to `nil`.
  init?(streamPartial: Partial)

  /// The total inverse of ``streamPartialValue``: members the stream never produced fall back
  /// to their initial values, recursively.
  ///
  /// Only absent members default, so a partial carrying just an `id` converts to a value with that
  /// `id`. A type with members implements this member-wise; the blanket default below discards the
  /// whole value when any part is missing.
  init(orInitial partial: Partial)
}

extension StreamParseable where Partial == Self {
  public var streamPartialValue: Partial {
    self
  }

  public init?(streamPartial: Partial) {
    self = streamPartial
  }

  // Disfavored so unapplied `String.init` / `Array.init` don't become ambiguous with `init(_:)`.
  @_disfavoredOverload
  public init(orInitial partial: Partial) {
    self = partial
  }
}

// Types with members must implement member-wise `init(orInitial:)`; `@inlinable` so cross-module
// conformers specialize.
extension StreamParseable where Self: StreamInitializable {
  @inlinable @_disfavoredOverload
  public init(orInitial partial: Partial) {
    self = Self(streamPartial: partial) ?? Self.streamInitialValue()
  }
}

extension StreamParseable
where Self: RawRepresentable, RawValue: StreamParseable, Partial == RawValue.Partial {
  @inlinable
  public var streamPartialValue: Partial {
    self.rawValue.streamPartialValue
  }

  // Enums preferring a default over failing on unknown raw values conform to `StreamInitializable`.
  @inlinable
  public init?(streamPartial: Partial) {
    guard let rawValue = RawValue(streamPartial: streamPartial),
      let value = Self(rawValue: rawValue)
    else {
      return nil
    }
    self = value
  }
}
