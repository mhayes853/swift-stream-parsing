internal import StreamParsingKeyDecoding

/// How `@StreamParseable` derives expected JSON keys from declared property, case, and label names.
///
/// ```swift
/// @StreamParseable(keyDecodingStrategy: .convertFromSnakeCase)
/// struct Tweet {
///   var createdAt: String          // "created_at"
///   var inReplyToStatusID: Int?    // "in_reply_to_status_id"
///   @StreamParseableMember(key: "full_text")
///   var text: String               // "full_text": explicit keys are never converted
/// }
/// ```
///
/// Applies only to the annotated type's own keys without an explicit `@StreamParseableMember(key:)`.
/// Declared names are converted once (at macro expansion for built-in cases, at schema build for
/// `.custom`) and matched exactly, following `JSONEncoder.KeyEncodingStrategy.convertToSnakeCase`
/// word splitting (e.g., `userID` -> `user_id`, `myURLValue` -> `my_url_value`).
@nonexhaustive
public enum StreamKeyDecodingStrategy: Sendable {
  case useDefaultKeys
  /// `createdAt` -> `created_at`.
  case convertFromSnakeCase
  /// `createdAt` -> `CREATED_AT`.
  case convertFromScreamingSnakeCase
  /// `createdAt` -> `created-at`.
  case convertFromKebabCase
  /// `createdAt` -> `CreatedAt`.
  case convertFromPascalCase
  /// Maps bare declared names to JSON keys when the schema is built. Must be deterministic and
  /// produce unique keys (collisions trap); evaluated inside `Partial` (public generics need
  /// `public` or `@usableFromInline` references).
  case custom(@Sendable (String) -> String)

  /// Returns the JSON key for `name` under this strategy.
  ///
  /// ```swift
  /// .custom { "x_" + StreamKeyDecodingStrategy.convertFromSnakeCase.key(for: $0) }
  /// ```
  public func key(for name: String) -> String {
    let conversion: StreamDefaultKeyConversion
    switch self {
    case .useDefaultKeys: return name
    case .convertFromSnakeCase: conversion = .snakeCase
    case .convertFromScreamingSnakeCase: conversion = .screamingSnakeCase
    case .convertFromKebabCase: conversion = .kebabCase
    case .convertFromPascalCase: conversion = .pascalCase
    case .custom(let convert): return convert(name)
    }
    return conversion.key(for: name)
  }
}
