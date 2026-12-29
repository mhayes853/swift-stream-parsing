internal import StreamParsingKeyDecoding
import SwiftSyntax

/// A resolved key selecting a field or case in a generated `Partial`.
/// Emit `expression` in generated code; `knownKey` is only available when the key resolves at macro expansion.
public struct StreamDecodedKey: Hashable, Sendable {
  private enum Storage: Hashable, Sendable {
    case known(String)
    case converted(name: String, strategy: String)
  }

  private let storage: Storage

  public init(knownKey key: String) {
    self.storage = .known(key)
  }

  /// Resolves `name` under `strategy` (`nil` keeps `name`). Built-in member spellings convert at
  /// macro expansion; other expressions defer to run time.
  public init(converting name: String, by strategy: ExprSyntax?) {
    guard let strategy else {
      self.storage = .known(name)
      return
    }
    let conversion: StreamDefaultKeyConversion
    switch Self.memberName(strategy) {
    case "useDefaultKeys":
      self.storage = .known(name)
      return
    case "convertFromSnakeCase": conversion = .snakeCase
    case "convertFromScreamingSnakeCase": conversion = .screamingSnakeCase
    case "convertFromKebabCase": conversion = .kebabCase
    case "convertFromPascalCase": conversion = .pascalCase
    default:
      self.storage = .converted(name: name, strategy: strategy.trimmedDescription)
      return
    }
    self.storage = .known(conversion.key(for: name))
  }

  private static func memberName(_ strategy: ExprSyntax) -> String? {
    guard let member = strategy.as(MemberAccessExprSyntax.self),
      member.declName.argumentNames == nil,
      member.base.map({
        ["StreamKeyDecodingStrategy", "StreamParsing.StreamKeyDecodingStrategy"]
          .contains($0.trimmedDescription)
      }) ?? true
    else { return nil }
    return member.declName.baseName.text
  }

  /// The key string if known at macro expansion, or `nil` for a custom runtime strategy.
  public var knownKey: String? {
    guard case .known(let key) = self.storage else { return nil }
    return key
  }

  var convertedName: String? {
    guard case .converted(let name, _) = self.storage else { return nil }
    return name
  }

  /// Expression evaluating to the key: a string literal, or a runtime `key(for:)` call on the custom strategy.
  /// Valid wherever the strategy expression is; custom strategies re-evaluate on each use.
  public var expression: ExprSyntax {
    switch self.storage {
    case .known(let key):
      ExprSyntax(StringLiteralExprSyntax(content: key))
    case .converted(let name, let strategy):
      """
      (\(raw: strategy) as StreamParsing.StreamKeyDecodingStrategy)\
      .key(for: \(StringLiteralExprSyntax(content: name)))
      """
    }
  }
}

extension StreamGenerationConfiguration {
  /// Keys selecting `field` in supplied order (emit the first): `explicitKeys` verbatim, or
  /// `field.name` converted via `keyDecodingStrategy` (empty for wildcard `_`).
  public func decodedKeys(for field: StreamParseableField) -> [StreamDecodedKey] {
    if let explicitKeys = field.explicitKeys {
      return explicitKeys.map(StreamDecodedKey.init(knownKey:))
    }
    guard field.name.tokenKind != .wildcard else { return [] }
    return [
      StreamDecodedKey(
        converting: StreamObjectGeneration.bareName(field.name), by: self.keyDecodingStrategy
      )
    ]
  }
}
