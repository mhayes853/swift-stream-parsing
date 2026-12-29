import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

/// Wire representation of a generated stream enum.
@nonexhaustive
public enum StreamEnumRepresentation: Hashable, Sendable {
  /// String raw value; partial strings resolve to the shortest matching prefix case.
  case stringRawValue
  /// Numeric raw value whose raw type serves as its own `Partial`.
  case numericRawValue(TypeSyntax)
  /// Case-keyed object (`{"case":{...}}`); unlabelled associated values use `_0`, `_1`, ....
  case caseKeyedObject
}

/// Describes one case of a generated stream enum.
public struct StreamParseableEnumCase: Sendable {
  public var name: TokenSyntax
  /// Explicit raw values (`.stringRawValue`) or object keys (`.caseKeyedObject`); ignored for `.numericRawValue`.
  /// When `nil`, defaults to `name` (converted by `keyDecodingStrategy` under `.caseKeyedObject` only).
  public var explicitKeys: [String]?
  /// Associated-value fields in order; wildcard (`_`) fields become positional `_<index>`.
  public var associatedValues: [StreamParseableField]
  /// Payload namespace holding `Partial` and `Value`, defaulting to `<Case>Payload` when associated values exist.
  public var payloadTypeName: TokenSyntax?

  public init(
    name: TokenSyntax,
    explicitKeys: [String]? = nil,
    associatedValues: [StreamParseableField] = [],
    payloadTypeName: TokenSyntax? = nil
  ) {
    self.name = name
    self.explicitKeys = explicitKeys
    self.associatedValues = associatedValues
    self.payloadTypeName = payloadTypeName
  }
}

/// Metadata passed when customizing an associated-value case's payload namespace.
public struct StreamEnumPayloadInfo {
  public let caseName: TokenSyntax
  public let payloadTypeName: TokenSyntax
  /// Associated-value fields with wildcard names resolved to `_<index>`.
  public let fields: [StreamParseableField]
  public let partialFields: [StreamPartialFieldDescriptor]

  /// Creates payload info, deriving `partialFields` using `configuration`.
  public init(
    caseName: TokenSyntax,
    payloadTypeName: TokenSyntax,
    fields: [StreamParseableField],
    configuration: StreamGenerationConfiguration
  ) {
    self.init(
      caseName: caseName,
      payloadTypeName: payloadTypeName,
      fields: fields,
      partialFields: StreamObjectGeneration(diagnosedFields: fields, configuration: configuration)
        .partialFields
    )
  }

  public init(
    caseName: TokenSyntax,
    payloadTypeName: TokenSyntax,
    fields: [StreamParseableField],
    partialFields: [StreamPartialFieldDescriptor]
  ) {
    self.caseName = caseName
    self.payloadTypeName = payloadTypeName
    self.fields = fields
    self.partialFields = partialFields
  }
}

/// Controls how an associated-value case's payload namespace is emitted.
public enum StreamEnumPayloadCustomization {
  /// Emit the generated namespace with additive `Partial` customizations.
  case generated(partial: StreamPartialCustomization)
  /// Emit a caller-supplied namespace exposing compatible nested `Partial` and `Value` types.
  case replacement(DeclSyntax)
}

/// Reusable plan for generating a stream enum's partial and conversion syntax.
/// Generated code expects the host file to `import StreamParsing`.
public struct StreamEnumGeneration: Sendable {
  public let cases: [StreamParseableEnumCase]
  public let representation: StreamEnumRepresentation
  /// Fallback case for `init(orInitial:)`; when `nil`, the host must conform to `StreamInitializable`.
  public let defaultCase: TokenSyntax?
  public let configuration: StreamGenerationConfiguration

  // Top-level partial for `.caseKeyedObject`; `nil` for raw-value enums.
  private let object: StreamObjectGeneration?
  private let entries: [Entry]

  private struct Entry: Sendable {
    // Escaped where needed; also its member name in an object partial.
    let name: String
    // Empty under `.caseKeyedObject`, whose keys are the object's.
    let rawValues: [String]
    let payload: Payload?
  }

  private struct Payload: Sendable {
    let caseName: TokenSyntax
    let typeNameToken: TokenSyntax
    let typeName: String
    // Parallel to `generation.fields`.
    let isLabeled: [Bool]
    let generation: StreamObjectGeneration
  }

  /// Creates and validates an enum generation plan, throwing `StreamObjectGenerationError` on
  /// duplicate keys, invalid inlining access, or invalid associated-value fields.
  public init(
    cases: [StreamParseableEnumCase],
    representation: StreamEnumRepresentation,
    defaultCase: TokenSyntax? = nil,
    configuration: StreamGenerationConfiguration = StreamGenerationConfiguration()
  ) throws {
    try self.init(
      cases: cases,
      representation: representation,
      defaultCase: defaultCase,
      configuration: configuration,
      isValidated: true
    )
  }

  /// Creates an unvalidated recovery plan for emitting expansion syntax after diagnosing source errors.
  public init(
    diagnosedCases cases: [StreamParseableEnumCase],
    representation: StreamEnumRepresentation,
    defaultCase: TokenSyntax? = nil,
    configuration: StreamGenerationConfiguration = StreamGenerationConfiguration()
  ) {
    try! self.init(
      cases: cases,
      representation: representation,
      defaultCase: defaultCase,
      configuration: configuration,
      isValidated: false
    )
  }

  private init(
    cases: [StreamParseableEnumCase],
    representation: StreamEnumRepresentation,
    defaultCase: TokenSyntax?,
    configuration: StreamGenerationConfiguration,
    isValidated: Bool
  ) throws {
    self.cases = cases
    self.representation = representation
    self.defaultCase = defaultCase
    self.configuration = configuration

    func generation(_ fields: [StreamParseableField]) throws -> StreamObjectGeneration {
      guard isValidated else {
        return StreamObjectGeneration(diagnosedFields: fields, configuration: configuration)
      }
      let generation = try StreamObjectGeneration(fields: fields, configuration: configuration)
      try generation.validateConversions(unparsedMembers: [])
      return generation
    }

    guard case .caseKeyedObject = representation else {
      // Raw values are never converted; validate them using object-generation key checks.
      let rawValues = cases.map { $0.explicitKeys ?? [StreamObjectGeneration.bareName($0.name)] }
      if case .stringRawValue = representation {
        _ = try generation(
          zip(cases, rawValues).map {
            StreamParseableField(name: $0.name, type: TypeSyntax("Never"), explicitKeys: $1)
          }
        )
      } else {
        _ = try generation([])
      }
      self.object = nil
      self.entries = zip(cases, rawValues).map {
        Entry(name: StreamObjectGeneration.memberName($0.name), rawValues: $1, payload: nil)
      }
      return
    }

    self.entries = try cases.map { enumCase in
      var payload: Payload?
      if !enumCase.associatedValues.isEmpty {
        // Unlabelled associated values use `_<position>` across all parameters, matching `Codable`.
        let fields = enumCase.associatedValues.enumerated().map { index, value in
          var field = value
          if value.name.tokenKind == .wildcard {
            field.name = .identifier("_\(index)")
            if field.explicitKeys == nil { field.explicitKeys = ["_\(index)"] }
          }
          return field
        }
        let typeNameToken = enumCase.payloadTypeName
          ?? .identifier(Self.defaultPayloadTypeName(forCaseNamed: StreamObjectGeneration.bareName(enumCase.name)))
        payload = Payload(
          caseName: enumCase.name,
          typeNameToken: typeNameToken,
          typeName: typeNameToken.trimmedDescription,
          isLabeled: enumCase.associatedValues.map { $0.name.tokenKind != .wildcard },
          generation: try generation(fields)
        )
      }
      return Entry(name: StreamObjectGeneration.memberName(enumCase.name), rawValues: [], payload: payload)
    }
    // Payload-less cases match `{}` via `StreamEmptyObject`.
    self.object = try generation(
      zip(cases, self.entries).map { enumCase, entry in
        StreamParseableField(
          name: enumCase.name,
          type: TypeSyntax("\(raw: entry.payload?.typeName ?? "StreamParsingCore.StreamEmptyObject")"),
          explicitKeys: enumCase.explicitKeys
        )
      }
    )
  }

  /// Case names paired with their `StreamFieldID` expressions in declaration order; empty for raw-value enums.
  public var fieldIdentifiers: [(name: TokenSyntax, identifier: ExprSyntax)] {
    self.object?.fieldIdentifiers ?? []
  }

  /// Top-level object `Partial` field descriptors, or `nil` for raw-value representations.
  public var partialFields: [StreamPartialFieldDescriptor]? {
    self.object?.partialFields
  }

  private var access: String { self.configuration.accessPrefix }
  private var inline: String { self.configuration.inlinableAttribute() }

  // MARK: - Partial

  /// Generates `typealias Partial` for raw-value enums, or the `Partial` struct (with `View.ResolvedView`
  /// and `View.resolved`) plus per-case payload namespaces for `.caseKeyedObject`.
  /// Throws `StreamObjectGenerationError.hooksRequireObjectRepresentation` if customizations or hooks are passed for raw-value enums.
  public func partialSyntax(
    in context: some MacroExpansionContext,
    partialCustomization: StreamPartialCustomization = StreamPartialCustomization(),
    payloadCustomization:
      (StreamEnumPayloadInfo) throws -> StreamEnumPayloadCustomization = { _ in
        .generated(partial: StreamPartialCustomization())
      },
    @MemberBlockItemListBuilder additionalMembers:
      () throws -> MemberBlockItemListSyntax = { [] },
    @MemberBlockItemListBuilder additionalViewMembers:
      () throws -> MemberBlockItemListSyntax = { [] },
    @CodeBlockItemListBuilder onFieldRecognized:
      (ExprSyntax, ExprSyntax) throws -> CodeBlockItemListSyntax = { _, _ in [] }
  ) throws -> MemberBlockItemListSyntax {
    guard let object = self.object else {
      guard partialCustomization.isEmpty,
        try additionalMembers().isEmpty, try additionalViewMembers().isEmpty,
        try onFieldRecognized(ExprSyntax("self"), ExprSyntax("field")).isEmpty
      else {
        throw StreamObjectGenerationError.hooksRequireObjectRepresentation
      }
      let partial =
        if case .numericRawValue(let type) = self.representation {
          type.trimmedDescription
        } else {
          "StreamParsingCore.StreamString"
        }
      return streamParsedMembers("\(self.access)typealias Partial = \(partial)")
    }

    let resolved = streamParsedMembers(self.resolvedViewSource())
    let partial = try object.structDeclarationSyntax(
      in: context,
      partialCustomization: partialCustomization,
      additionalMembers: additionalMembers,
      additionalViewMembers: {
        resolved
        try additionalViewMembers()
      },
      onFieldRecognized: onFieldRecognized
    )
    var sources = [partial.trimmedDescription]
    for payload in self.entries.compactMap(\.payload) {
      let generation = payload.generation
      let customization = try payloadCustomization(StreamEnumPayloadInfo(
        caseName: payload.caseName,
        payloadTypeName: payload.typeNameToken,
        fields: generation.fields,
        partialFields: generation.partialFields
      ))
      let partialCustomization: StreamPartialCustomization
      switch customization {
      case .replacement(let declaration):
        sources.append(declaration.trimmedDescription)
        continue
      case .generated(let customization):
        partialCustomization = customization
      }
      let stored = generation.fields
        .map { "\(self.access)var \(StreamObjectGeneration.memberName($0.name)): \($0.type.trimmedDescription)" }
        .joined(separator: "\n")
      // `Value` mirrors the payload fields so object conversions rebuild the case payload.
      sources.append(
        """
        \(self.access)enum \(payload.typeName) {
        \(streamIndented(try generation.structDeclarationSyntax(
          in: context, partialCustomization: partialCustomization
        ).trimmedDescription, by: 2))

          \(self.access)struct Value: \(TypeSyntax.streamParseable) {
        \(streamIndented(stored, by: 4))

            \(self.access)typealias Partial = \(payload.typeName).Partial

        \(streamIndented(try! generation.conversionsSyntax().trimmedDescription, by: 4))
          }
        }
        """
      )
    }
    return streamParsedMembers(sources.joined(separator: "\n\n"))
  }

  // Single-pattern cases because Swift 6.3/6.4 lacks multi-pattern `~Copyable` switches. Lives on
  // `View` so interior pointers borrow storage instead of dangling.
  private func resolvedViewSource() -> String {
    guard !self.entries.isEmpty else { return "" }
    let mode = self.configuration.viewMode
    let viewCases = self.entries
      .map { entry in
        entry.payload.map { "  case \(entry.name)(\($0.typeName).Partial.View)" }
          ?? "  case \(entry.name)"
      }
      .joined(separator: "\n")
    let resolveArms = self.entries.enumerated()
      .map { index, entry in
        guard let payload = entry.payload else {
          return "case \(index):\n  return .\(entry.name)"
        }
        let view = ".\(entry.name)(\(payload.typeName).Partial.streamView(streamAddress))"
        return """
          case \(index):
            guard let streamAddress = StreamParsingCore._streamMemberAddress(&self._streamStorage.pointee.\(entry.name)) else {
              return .unresolved
            }
            return \(mode.borrowedView(view))
          """
      }
      .joined(separator: "\n")
    return """
      \(mode.unsafeAttribute)\(self.access)enum ResolvedView: \(mode.viewConstraints) {
        case unresolved
        case ambiguous
      \(viewCases)
      }

      \(self.inline)\(self.access)var resolved: ResolvedView {
        \(mode.lifetimeAttribute(borrowing: "self", indentation: "  "))get {
      \(streamIndented(self.countArms(storage: "self._streamStorage.pointee"), by: 4))
          guard streamMatches == 1 else {
            if streamMatches == 0 {
              return .unresolved
            }
            return .ambiguous
          }
          switch streamMatched {
      \(streamIndented(resolveArms, by: 4))
          default:
            return .unresolved
          }
        }
      }
      """
  }

  // Exactly one member must be present, matching `JSONDecoder`.
  private func countArms(storage: String) -> String {
    let arms = self.entries.enumerated().map { index, entry in
      """
      if \(storage).\(entry.name) != nil {
        streamMatched = \(index)
        streamMatches += 1
      }
      """
    }
    return (["var streamMatched = -1", "var streamMatches = 0"] + arms).joined(separator: "\n")
  }

  // MARK: - Conversions

  /// Generates `streamPartialValue`, `init?(streamPartial:)`, and (when `defaultCase` is set) `init(orInitial:)`.
  /// When `partialValueInlining` is `nil`, `streamPartialValue` defaults to `.never` for `.caseKeyedObject` (to stay library-evolution safe) and `configuration.inlining` otherwise.
  public func conversionsSyntax(
    partialValueInlining: StreamInliningMode? = nil
  ) -> MemberBlockItemListSyntax {
    var sources = [
      self.streamPartialValueSource(inlining: partialValueInlining),
      streamDeclarationSource(
        "\(self.inline)\(self.access)init?(streamPartial partial: Partial)",
        body: self.strictBody()
      ),
    ]
    if let defaultCase = self.defaultCase {
      sources.append(
        streamDeclarationSource(
          "\(self.inline)\(self.access)init(orInitial partial: Partial)",
          body: self.fallbackBody(defaultCase)
        )
      )
    }
    return streamParsedMembers(sources.joined(separator: "\n\n"))
  }

  private func streamPartialValueSource(inlining: StreamInliningMode?) -> String {
    let body: String
    var inlining = inlining
    switch self.representation {
    case .stringRawValue:
      body = "self.rawValue.streamPartialValue"
    case .numericRawValue:
      body = "self.rawValue"
    default:
      inlining = inlining ?? .never
      let arms = self.entries.map { entry -> String in
        guard let payload = entry.payload else {
          return "case .\(entry.name):\n  return Partial(\(entry.name): StreamParsingCore.StreamEmptyObject())"
        }
        let fields = payload.generation.fields
        let names = fields.map { StreamObjectGeneration.memberName($0.name) }
        let arguments = zip(fields, names)
          .map { "\($1): \(StreamObjectGeneration.partialValueExpression(for: $0, value: $1))" }
          .joined(separator: ", ")
        return """
          case .\(entry.name)(\(names.map { "let \($0)" }.joined(separator: ", "))):
            return Partial(\(entry.name): \(payload.typeName).Partial(\(arguments)))
          """
      }
      body = arms.isEmpty ? "switch self {}" : "switch self {\n\(arms.joined(separator: "\n"))\n}"
    }
    return streamDeclarationSource(
      "\(self.configuration.inlinableAttribute(inlining))\(self.access)var streamPartialValue: Partial",
      body: body
    )
  }

  private func strictBody() -> String {
    switch self.representation {
    case .stringRawValue: self.stringMatchBody()
    case .numericRawValue: "self.init(rawValue: partial)"
    default: self.objectResolveBody()
    }
  }

  // Exact word switch first (jump table); misses fall through to length-sorted prefix checks so
  // partial reads pick the shortest matching case.
  private func stringMatchBody() -> String {
    let candidates = self.entries.flatMap { entry in entry.rawValues.map { (key: $0, name: entry.name) } }
    let exactArms = candidates.map { candidate in
      let label = streamWordCaseLabel(
        candidate.key,
        input: "partial",
        byteCount: DeclReferenceExprSyntax(baseName: .identifier("streamCount"))
      )
      return "\(label):\n  self = .\(candidate.name)\n  return"
    }
    // Declaration order breaks equal-length ties.
    let prefixArms = candidates.enumerated()
      .sorted {
        let left = $0.element.key.utf8.count
        let right = $1.element.key.utf8.count
        return left == right ? $0.offset < $1.offset : left < right
      }
      .map { _, candidate in
        """
        if partial.isUTF8Prefix(of: \(StringLiteralExprSyntax(content: candidate.key).trimmedDescription)) {
          self = .\(candidate.name)
          return
        }
        """
      }

    // Reject empty strings unless a case spells `""`, so an opening quote doesn't match early.
    var lines = [String]()
    if !exactArms.isEmpty { lines.append("let streamCount = partial.utf8Count") }
    if !candidates.contains(where: { $0.key.isEmpty }) {
      let count = exactArms.isEmpty ? "partial.utf8Count" : "streamCount"
      lines.append("guard \(count) > 0 else {\n  return nil\n}")
    }
    if !exactArms.isEmpty {
      lines.append("switch partial._streamPaddedLeadingWord() {")
      lines.append(contentsOf: exactArms)
      lines.append("default:\n  break\n}")
    }
    lines.append(contentsOf: prefixArms)
    lines.append("return nil")
    return lines.joined(separator: "\n")
  }

  // Count first, because a payload case can still fail if incomplete.
  private func objectResolveBody() -> String {
    let arms = self.entries.enumerated()
      .map { index, entry in
        guard let payload = entry.payload else {
          return "case \(index):\n  self = .\(entry.name)"
        }
        return """
          case \(index):
            guard let streamValue = \(payload.typeName).Value(streamPartial: partial.\(entry.name)!) else {
              return nil
            }
            self = .\(entry.name)(\(Self.caseArguments(payload, from: "streamValue")))
          """
      }
      .joined(separator: "\n")
    return """
      \(self.countArms(storage: "partial"))
      guard streamMatches == 1 else {
        return nil
      }
      switch streamMatched {
      \(arms)
      default:
        return nil
      }
      """
  }

  // Payload-bearing defaults fill missing fields via `Value(orInitial:)`.
  private func fallbackBody(_ defaultCase: TokenSyntax) -> String {
    let name = StreamObjectGeneration.memberName(defaultCase)
    guard let payload = self.entries.first(where: { $0.name == name })?.payload else {
      return "self = Self(streamPartial: partial) ?? .\(name)"
    }
    return """
      if let streamMatched = Self(streamPartial: partial) {
        self = streamMatched
        return
      }
      let streamDefaultValue = \(payload.typeName).Value(
        orInitial: partial.\(name) ?? \(payload.typeName).Partial.streamInitialValue()
      )
      self = .\(name)(\(Self.caseArguments(payload, from: "streamDefaultValue")))
      """
  }

  private static func caseArguments(_ payload: Payload, from source: String) -> String {
    zip(payload.generation.fields, payload.isLabeled)
      .map { field, isLabeled in
        let value = "\(source).\(StreamObjectGeneration.memberName(field.name))"
        return isLabeled ? "\(StreamObjectGeneration.bareName(field.name)): \(value)" : value
      }
      .joined(separator: ", ")
  }

  // `text` -> `TextPayload`; the suffix avoids Swift keywords.
  package static func defaultPayloadTypeName(forCaseNamed bareName: String) -> String {
    guard let first = bareName.first else { return "Payload" }
    return first.uppercased() + bareName.dropFirst() + "Payload"
  }
}
