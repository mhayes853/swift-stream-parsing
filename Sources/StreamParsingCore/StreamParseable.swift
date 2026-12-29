/// A type that can be parsed incrementally via its ``Partial`` state (typically synthesized by
/// `@StreamParseable`).
public protocol StreamParseable {
  /// Incremental state exposed during parsing (defaults to `Self` for scalars).
  associatedtype Partial: StreamPartial = Self

  var streamPartialValue: Partial { get }

  /// Strict conversion from a partial; returns `nil` if any required member is missing or unrepresentable.
  init?(streamPartial: Partial)

  /// Total conversion from a partial, recursively filling missing members with their initial values.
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
