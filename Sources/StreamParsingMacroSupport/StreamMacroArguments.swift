import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxMacros

/// Unparseable macro argument error collected by `StreamMacroArguments`.
/// Collected rather than emitted so multi-role macros can diagnose from a single role.
public struct StreamMacroArgumentError: Error, Sendable, CustomStringConvertible {
  public let node: Syntax
  public let message: String

  public init(node: some SyntaxProtocol, message: String) {
    self.node = Syntax(node)
    self.message = message
  }

  public var diagnostic: Diagnostic {
    Diagnostic(node: self.node, message: MacroExpansionErrorMessage(self.message))
  }

  public var description: String { self.message }
}

/// Stream generation options parsed syntactically from a macro attribute (best effort, never evaluated).
/// Unknown labels and explicit `nil` are ignored; malformed known labels (`partialMembers:`,
/// `partialStrings:`, `keyDecodingStrategy:`, `schemaCache:`, `key:`, `keyNames:`, `initialCapacity:`, `completedConversion:`) record into `errors`.
public struct StreamMacroArguments: Sendable {
  public var partialMembers: StreamPartialMembers?
  public var partialStrings: StreamPartialStrings?
  public var keyDecodingStrategy: ExprSyntax?
  public var schemaCache: ExprSyntax?
  /// Parsed from `key:` or `keyNames:` (not transformed by `keyDecodingStrategy`).
  public var explicitKeys: [String]?
  public var initialCapacity: Int?
  public var completedConversion: TypeSyntax?
  public var errors: [StreamMacroArgumentError]

  public init(
    partialMembers: StreamPartialMembers? = nil,
    partialStrings: StreamPartialStrings? = nil,
    keyDecodingStrategy: (any ExprSyntaxProtocol)? = nil,
    schemaCache: (any ExprSyntaxProtocol)? = nil,
    explicitKeys: [String]? = nil,
    initialCapacity: Int? = nil,
    completedConversion: (any TypeSyntaxProtocol)? = nil,
    errors: [StreamMacroArgumentError] = []
  ) {
    self.partialMembers = partialMembers
    self.partialStrings = partialStrings
    self.keyDecodingStrategy = keyDecodingStrategy.map { ExprSyntax($0) }
    self.schemaCache = schemaCache.map { ExprSyntax($0) }
    self.explicitKeys = explicitKeys
    self.initialCapacity = initialCapacity
    self.completedConversion = completedConversion.map { TypeSyntax($0) }
    self.errors = errors
  }

  /// Parses known stream options from `attribute`, naming it as written in any `errors`.
  public init(parsing attribute: AttributeSyntax) {
    let arguments = attribute.arguments?.as(LabeledExprListSyntax.self) ?? []
    self.init(
      parsing: arguments,
      attributeName: attribute.attributeName.trimmedDescription,
      at: attribute
    )
  }

  private init(parsing arguments: LabeledExprListSyntax, attributeName: String, at node: some SyntaxProtocol) {
    self.init()
    func written(_ label: String) -> ExprSyntax? {
      guard let expression = arguments.first(where: { $0.label?.text == label })?.expression,
        !expression.is(NilLiteralExprSyntax.self)
      else { return nil }
      return expression
    }
    func read<Value>(
      _ label: String,
      _ parse: (ExprSyntax, String) throws(StreamMacroArgumentError) -> Value
    ) -> Value? {
      guard let expression = written(label) else { return nil }
      do {
        return try parse(expression, "@\(attributeName)(\(label):)")
      } catch {
        self.errors.append(error)
        return nil
      }
    }
    self.partialMembers = read("partialMembers", Self.partialMembers)
    self.partialStrings = read("partialStrings", Self.partialStrings)
    self.keyDecodingStrategy = written("keyDecodingStrategy")
    self.schemaCache = written("schemaCache")
    if written("key") != nil, written("keyNames") != nil {
      self.errors.append(
        StreamMacroArgumentError(
          node: node, message: "@\(attributeName) takes either key: or keyNames:, not both."
        )
      )
    } else if let key = read("key", Self.key) {
      self.explicitKeys = [key]
    } else {
      self.explicitKeys = read("keyNames", Self.keyNames)
    }
    self.initialCapacity = read("initialCapacity", Self.initialCapacity)
    self.completedConversion = read("completedConversion", Self.completedConversion)
  }
}

// MARK: - Spellings

extension StreamMacroArguments {
  private static func partialMembers(
    _ expression: ExprSyntax,
    label: String
  ) throws(StreamMacroArgumentError) -> StreamPartialMembers {
    switch Self.memberName(expression) {
    case "optional": return .optional
    case "initialValue": return .initialValue
    default:
      throw StreamMacroArgumentError(
        node: expression, message: "\(label) requires .optional or .initialValue."
      )
    }
  }

  private static func partialStrings(
    _ expression: ExprSyntax,
    label: String
  ) throws(StreamMacroArgumentError) -> StreamPartialStrings {
    switch Self.memberName(expression) {
    case "streamString": return .streamString
    case "string": return .string
    default:
      throw StreamMacroArgumentError(
        node: expression, message: "\(label) requires .streamString or .string."
      )
    }
  }

  private static func completedConversion(
    _ expression: ExprSyntax,
    label: String
  ) throws(StreamMacroArgumentError) -> TypeSyntax {
    guard let member = expression.as(MemberAccessExprSyntax.self),
      member.declName.baseName.text == "self", let base = member.base
    else {
      throw StreamMacroArgumentError(
        node: expression, message: "\(label) requires a strategy type followed by .self."
      )
    }
    return TypeSyntax(stringLiteral: base.trimmedDescription)
  }

  // Negative numbers are prefix operator expressions, not literals, so they are rejected here.
  private static func initialCapacity(
    _ expression: ExprSyntax,
    label: String
  ) throws(StreamMacroArgumentError) -> Int {
    guard let value = Self.integerLiteralValue(expression) else {
      throw StreamMacroArgumentError(
        node: expression, message: "\(label) requires a nonnegative integer literal."
      )
    }
    return value
  }

  private static func key(
    _ expression: ExprSyntax,
    label: String
  ) throws(StreamMacroArgumentError) -> String {
    guard let key = expression.as(StringLiteralExprSyntax.self)?.representedLiteralValue else {
      throw StreamMacroArgumentError(node: expression, message: "\(label) requires a string literal.")
    }
    guard !key.isEmpty else {
      throw StreamMacroArgumentError(node: expression, message: "\(label) must not be empty.")
    }
    return key
  }

  private static func keyNames(
    _ expression: ExprSyntax,
    label: String
  ) throws(StreamMacroArgumentError) -> [String] {
    let notALiteral = StreamMacroArgumentError(
      node: expression, message: "\(label) requires a string array literal."
    )
    guard let array = expression.as(ArrayExprSyntax.self), !array.elements.isEmpty else {
      throw notALiteral
    }
    var keys = [String]()
    for element in array.elements {
      guard let key = element.expression.as(StringLiteralExprSyntax.self)?.representedLiteralValue
      else { throw notALiteral }
      keys.append(key)
    }
    guard !keys.contains(where: \.isEmpty) else {
      throw StreamMacroArgumentError(
        node: expression, message: "\(label) must not contain an empty name."
      )
    }
    return keys
  }

  // Accepts bare or qualified member spellings (`.string`, `StreamPartialStrings.string`).
  private static func memberName(_ expression: ExprSyntax) -> String? {
    guard let member = expression.as(MemberAccessExprSyntax.self),
      member.declName.argumentNames == nil
    else { return nil }
    return member.declName.baseName.text
  }

  private static func integerLiteralValue(_ expression: ExprSyntax) -> Int? {
    guard let literal = expression.as(IntegerLiteralExprSyntax.self) else { return nil }
    let text = String(literal.literal.text.filter { $0 != "_" })
    if text.hasPrefix("0x") || text.hasPrefix("0X") {
      return Int(text.dropFirst(2), radix: 16)
    }
    if text.hasPrefix("0o") || text.hasPrefix("0O") {
      return Int(text.dropFirst(2), radix: 8)
    }
    if text.hasPrefix("0b") || text.hasPrefix("0B") {
      return Int(text.dropFirst(2), radix: 2)
    }
    return Int(text, radix: 10)
  }
}
