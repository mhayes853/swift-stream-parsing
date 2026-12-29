// MARK: - Macros

/// Generates a ``StreamParseable`` conformance and `Partial` type for a struct or enum.
///
/// ```swift
/// @StreamParseable struct Payload { var id: Int }
/// ```
///
/// Enums parse `Codable` shapes (`String`/numeric raw values, or `{"case":{...}}` keyed by label
/// or `_0`, `_1`, ...); name a fallback case with ``StreamParseableDefault()`` or
/// `StreamInitializable`. Partial `String`-raw values resolve to the shortest matching prefix via
/// `Partial.View.resolved`.
///
/// Generic structs (and structs nested in generics) require parsed type parameters to conform to
/// ``StreamParseable``; generic enums are unsupported. Declare conditional `Sendable` on `Partial`
/// manually if needed:
///
/// ```swift
/// @StreamParseable struct Page<Item: StreamParseable> { var items: [Item] }
/// extension Page.Partial: Sendable where Item.Partial: Sendable {}
/// ```
///
/// - Parameters:
///   - partialMembers: Initializer mode for generated partial properties (``PartialMembersMode``).
///   - partialStrings: Storage for `String` leaves of this type's own members
///     (``PartialStringStorage``); overridden per member by
///     ``StreamParseableMember(key:keyNames:initialCapacity:partialStrings:)``:
///
///     ```swift
///     @StreamParseable(partialStrings: .string)
///     struct Message {
///       var role: String      // Partial: String?
///       var tags: [String]    // Partial: StreamArray<String>?
///     }
///     ```
///   - keyDecodingStrategy: Derives JSON keys for members/cases without explicit keys
///     (``StreamKeyDecodingStrategy``). Built-in strategies expand at compile time; custom
///     expressions run at schema build time. Unsupported on raw-value enums.
///   - schemaCache: Cache storing the generated schema (defaults to ``StreamSchemaCache/shared``).
///     Evaluated inside `Partial`, so qualify fully or use a leading dot; public generics require a
///     `public` or `@usableFromInline` cache. Unsupported on raw-value enums:
///
///     ```swift
///     enum ToolSchemas { static let cache = StreamSchemaCache() }
///
///     @StreamParseable(schemaCache: ToolSchemas.cache) struct ToolCall { var name: String }
///     ```
@attached(
  extension,
  conformances: StreamParseable,
  names: named(Partial),
  named(init),
  arbitrary
)
@attached(member, names: named(streamPartialValue))
public macro StreamParseable(
  partialMembers: PartialMembersMode = .optional,
  partialStrings: PartialStringStorage = .streamString,
  keyDecodingStrategy: StreamKeyDecodingStrategy = .useDefaultKeys,
  schemaCache: StreamSchemaCache = .shared
) =
  #externalMacro(module: "StreamParsingMacros", type: "StreamParseableMacro")

/// Configures how `@StreamParseable` reads a stored property or enum case.
///
/// Write at least one argument in declaration order (multiple attributes may split them):
///
/// ```swift
/// @StreamParseable
/// struct Payload {
///   @StreamParseableMember(key: "user_id")
///   var id: Int
///
///   @StreamParseableMember(keyNames: ["status", "state"])
///   var stage: String
///
///   @StreamParseableMember(initialCapacity: 32, partialStrings: .string)
///   var summary: String
/// }
/// ```
///
/// - Parameters:
///   - key: Explicit JSON key (bypasses ``StreamKeyDecodingStrategy``).
///   - keyNames: Alias JSON keys routing to this member; mutually exclusive with `key`.
///   - initialCapacity: Pre-allocation hint (element count for arrays, key count for dictionaries,
///     decoded UTF-8 byte count for strings).
///   - partialStrings: Overrides `@StreamParseable(partialStrings:)` for every `String` leaf of
///     this member's type.
@attached(peer)
public macro StreamParseableMember(
  key: String? = nil,
  keyNames: [String]? = nil,
  initialCapacity: Int? = nil,
  partialStrings: PartialStringStorage? = nil
) =
  #externalMacro(module: "StreamParsingMacros", type: "StreamParseableMemberMacro")

/// Marks the fallback enum case used by ``StreamParseable/init(orInitial:)`` when no valid value
/// arrived; strict `init(streamPartial:)` still returns `nil`.
///
/// ```swift
/// @StreamParseable
/// enum Stage: String {
///   @StreamParseableDefault
///   case unknown
///   case live
/// }
/// ```
@attached(peer)
public macro StreamParseableDefault() =
  #externalMacro(module: "StreamParsingMacros", type: "StreamParseableDefaultMacro")

/// Excludes a stored property from the generated `Partial`.
///
/// ```swift
/// struct Payload {
///   @StreamParseableIgnored
///   var transientState: String?
/// }
/// ```
@attached(peer)
public macro StreamParseableIgnored() =
  #externalMacro(module: "StreamParsingMacros", type: "StreamParseableIgnoredMacro")

// MARK: - Helpers

/// Controls how generated `Partial` properties are initialized. Must be spelled as a literal case.
public enum PartialMembersMode: Hashable, Sendable {
  /// Optional members defaulting to `nil`.
  case optional
  /// Non-optional members initialized via ``StreamInitializable/streamInitialValue()``.
  case initialValue
}

/// Controls how a generated `Partial` stores `String` members. Must be spelled as a literal case.
public enum PartialStringStorage: Hashable, Sendable {
  /// ``StreamString`` (default): stores raw UTF-8 with shared sealed blocks for O(1) snapshots.
  case streamString
  /// Swift `String`: decodes on each chunk and copies whole on append after a snapshot.
  case string
}

/// Converts a member from a completed JSON source representation via `ConvertedPartial<Conversion>`.
///
/// ```swift
/// @StreamParseable struct Event {
///   @StreamParseableMember(completedConversion: UnixSecondsDate.self)
///   var createdAt: Date = Date(timeIntervalSince1970: 0)
///
///   @StreamParseableMember(key: "updated_at", completedConversion: UnixSecondsDate.self)
///   var updatedAt: Date? = nil
///
///   @StreamParseableMember(completedConversion: UnixSecondsDate.Optional.Array.self)
///   var checkpoints: [Date?] = []
/// }
/// ```
///
/// Chain `.Array`, `.Dictionary`, or `.Optional` on the element's strategy for collections.
/// Non-optional members require a default value for `init(orInitial:)`; `initialCapacity` and
/// `partialStrings` are not supported.
@attached(peer)
public macro StreamParseableMember<Conversion: StreamCompletedValueConversion>(
  key: String? = nil,
  keyNames: [String]? = nil,
  completedConversion: Conversion.Type
) = #externalMacro(module: "StreamParsingMacros", type: "StreamParseableMemberMacro")
