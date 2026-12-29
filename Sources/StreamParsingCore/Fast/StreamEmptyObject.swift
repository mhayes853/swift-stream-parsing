// Empty object partial for payload-less enum cases (`{"live":{}}`). `.object`-shaped so non-object
// tokens (e.g. `{"live":5}`) fail with a type mismatch.
public struct StreamEmptyObject: Sendable, Hashable, BitwiseCopyable {
  public init() {}
}

extension StreamEmptyObject: StreamInitializable {
  @inlinable
  public static func streamInitialValue() -> Self { Self() }
}

extension StreamEmptyObject: StreamPartial {
  // No matcher, so every key routes to `.ignore` and is skipped whole. See
  // `StreamSchema.KeyRouting`.
  public static let streamSchema = StreamSchema(shape: .object)
}

extension StreamEmptyObject: StreamParseableObject {}

extension StreamEmptyObject: StreamParseable {
  public typealias Partial = Self
}
