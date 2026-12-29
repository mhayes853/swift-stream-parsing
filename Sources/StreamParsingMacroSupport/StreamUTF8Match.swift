import SwiftSyntax
import SwiftSyntaxBuilder

/// Generates byte-exact UTF-8 equality predicates against a `Span<UInt8>`-like byte buffer
/// providing `count`, `_streamPaddedLeadingWord()`, and `_streamPaddedWord(at:)`.
public struct StreamUTF8Match: Hashable, Sendable {
  public let value: String

  public init(_ value: String) {
    self.value = value
  }

  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.value.utf8.elementsEqual(rhs.value.utf8)
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(Array(self.value.utf8))
  }

  /// Emits a UTF-8 equality predicate; `bytes` may be evaluated more than once.
  public func condition(matching bytes: some ExprSyntaxProtocol) -> ExprSyntax {
    guard !self.value.isEmpty else { return "(\(bytes)).count == 0" }
    let remaining = streamRemainingUTF8Condition(self, matching: bytes)
    // Count check short-circuits empty spans before `_streamPaddedLeadingWord()` sees a nil base.
    let leading = streamUTF8WordLiteral(self.value, at: 0)
    return "\(remaining) && (\(bytes))._streamPaddedLeadingWord() == \(leading)"
  }
}

/// Byte-exact UTF-8 disjunction predicate over several strings.
public struct StreamUTF8MatchSet: Hashable, Sendable {
  public let values: [String]

  public init(_ values: some Sequence<String>) {
    self.values = Array(values)
  }

  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.values.map { Array($0.utf8) } == rhs.values.map { Array($0.utf8) }
  }

  public func hash(into hasher: inout Hasher) {
    self.values.forEach { hasher.combine(Array($0.utf8)) }
  }

  /// Emits a predicate matching any string (`false` if empty); `bytes` may be evaluated more than once.
  public func condition(matching bytes: some ExprSyntaxProtocol) -> ExprSyntax {
    let conditions = self.values.map { StreamUTF8Match($0).condition(matching: bytes) }
    guard let first = conditions.first else { return ExprSyntax(BooleanLiteralExprSyntax(false)) }
    return conditions.dropFirst().reduce(first) { "\($0) || (\($1))" }
  }
}
