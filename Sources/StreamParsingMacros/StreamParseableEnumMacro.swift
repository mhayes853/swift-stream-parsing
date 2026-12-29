import StreamParsingMacroSupport
import SwiftDiagnostics
import SwiftParser
import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

// Only `String`-raw enums resolve mid-value; keys and numbers arrive whole.
extension StreamParseableMacro {
  enum EnumRawKind {
    case string
    case scalar(String)
    // Case-name-keyed object form (`Codable`).
    case none
  }

  struct EnumCase {
    // As written, backticks and all.
    let reference: String
    // `nil` uses the case name, converted by `keyDecodingStrategy`.
    let explicitKeys: [String]?
    let isDefault: Bool
    let associatedValues: [AssociatedValue]
  }

  // `Codable` keys associated values by label, or `_0`, `_1`, ... across all parameters (verified
  // against `JSONEncoder`).
  struct AssociatedValue {
    let label: String
    let isLabeled: Bool
    let type: TypeSyntax
  }

  static func associatedValues(in parameterClause: EnumCaseParameterClauseSyntax?) -> [AssociatedValue] {
    guard let parameterClause else { return [] }
    return parameterClause.parameters.enumerated().map { index, parameter in
      if let firstName = parameter.firstName, firstName.tokenKind != .wildcard {
        return AssociatedValue(
          label: StreamObjectGeneration.bareName(firstName), isLabeled: true, type: parameter.type
        )
      }
      return AssociatedValue(label: "_\(index)", isLabeled: false, type: parameter.type)
    }
  }

  // Closed list because macros cannot resolve types; unrecognized raw types are diagnosed by
  // `diagnoseUnsupportedRawType`.
  static let scalarRawTypeNames: Set<String> = [
    "Int", "Int8", "Int16", "Int32", "Int64", "Int128",
    "UInt", "UInt8", "UInt16", "UInt32", "UInt64", "UInt128",
    "Double", "Float"
  ]

  static func enumRawKind(for declaration: EnumDeclSyntax) -> EnumRawKind {
    // Swift requires the raw type first in the inheritance clause.
    guard let first = declaration.inheritanceClause?.inheritedTypes.first else { return .none }
    let name = Self.lastComponent(of: first.type)
    if name == "String" { return .string }
    if Self.scalarRawTypeNames.contains(name) { return .scalar(name) }
    return .none
  }

  static func enumCases(
    in declaration: EnumDeclSyntax,
    rawKind: EnumRawKind,
    keyDecodingStrategy: ExprSyntax? = nil,
    context: DiagnosticSink
  ) -> [EnumCase] {
    var cases = [EnumCase]()
    var sawDefault = false
    var seenMatchNames = Set<String>()
    var seenPayloadTypes = Set<String>()
    for member in declaration.memberBlock.members {
      guard let caseDecl = member.decl.as(EnumCaseDeclSyntax.self) else { continue }

      let isDefaultDecl =
        Self.attribute(named: "StreamParseableDefault", in: caseDecl.attributes) != nil
      if isDefaultDecl, caseDecl.elements.count > 1 {
        Self.diagnoseAmbiguousDefaultCase(in: caseDecl, context: context)
      }
      if isDefaultDecl, sawDefault {
        Self.diagnoseDuplicateDefaultCase(in: caseDecl, context: context)
      }
      // Attributes belong to the case declaration, so diagnose once per decl.
      let explicitKeyNames = Self.explicitKeyNames(
        in: Self.memberAttributes(in: caseDecl.attributes, context: context)
      )

      for element in caseDecl.elements {
        let associatedValues = Self.associatedValues(in: element.parameterClause)
        let bareName = StreamObjectGeneration.bareName(element.name)
        var defaultName = bareName
        if case .string = rawKind, let rawValue = element.rawValue?.value {
          // Empty string literal (`case none = ""`) is a valid sentinel raw value.
          if let literal = rawValue.as(StringLiteralExprSyntax.self)?.representedLiteralValue {
            defaultName = literal
          } else {
            Self.diagnoseNonLiteralRawValue(in: element, context: context)
          }
        }

        // `String`-raw keeps its raw value alongside aliases so round-tripping works.
        var matchNames = explicitKeyNames ?? [defaultName]
        if case .string = rawKind, !matchNames.contains(defaultName) {
          matchNames.insert(defaultName, at: 0)
        }
        let convertsKeys = Self.hasGeneratedSchema(rawKind) && explicitKeyNames == nil

        for name in matchNames {
          Self.claimKey(
            of: name, converting: convertsKeys, by: keyDecodingStrategy, in: &seenMatchNames,
            noun: "Name", claimant: "case", at: element, context: context
          )
        }
        // Swift already keeps labels distinct; only key conversion can collide them.
        if keyDecodingStrategy != nil {
          var seenLabels = Set<String>()
          for value in associatedValues where value.isLabeled {
            Self.claimKey(
              of: value.label, converting: true, by: keyDecodingStrategy, in: &seenLabels,
              claimant: "associated value", at: element, context: context
            )
          }
        }
        if case .none = rawKind {
          let generated: String? =
            switch bareName {
            case "unresolved", "ambiguous": "'ResolvedView.\(bareName)' sentinel"
            case "resolved": "'View.resolved' property"
            case "ResolvedView": "'View.ResolvedView' enum"
            default: nil
            }
          if let generated {
            context.diagnose(
              Self.error(
                element,
                """
                Case '\(bareName)' collides with the generated \(generated). Rename the case; \
                @StreamParseableMember(key: "\(bareName)") keeps its wire name.
                """
              )
            )
          }
          let payloadType = StreamEnumGeneration.defaultPayloadTypeName(forCaseNamed: bareName)
          if !associatedValues.isEmpty, !seenPayloadTypes.insert(payloadType).inserted {
            context.diagnose(
              Self.error(
                element,
                """
                Case '\(bareName)' generates the payload type \
                '\(payloadType)', which another case already \
                generates. Case names that differ only in capitalisation cannot both carry a \
                payload.
                """
              )
            )
          }
        }

        cases.append(
          EnumCase(
            reference: element.name.trimmedDescription,
            explicitKeys: convertsKeys ? nil : matchNames,
            isDefault: isDefaultDecl && !sawDefault,
            associatedValues: associatedValues
          )
        )
        if isDefaultDecl { sawDefault = true }
      }
    }
    return cases
  }
}

// MARK: - Expansion

extension StreamParseableMacro {
  static func enumMemberExpansion(
    declaration: EnumDeclSyntax,
    lexicalContext: [Syntax],
    partialStrings: StreamPartialStrings,
    in context: DiagnosticSink
  ) throws -> [DeclSyntax] {
    guard !Self.hasExistingStreamPartialValue(in: declaration.memberBlock.members) else {
      return []
    }
    let rawKind = Self.enumRawKind(for: declaration)
    let cases = Self.enumCases(in: declaration, rawKind: rawKind, context: context)
    let generation = Self.enumGeneration(
      for: declaration, lexicalContext: lexicalContext, rawKind: rawKind, cases: cases,
      partialStrings: partialStrings
    )
    return [Self.splitConversions(generation.conversionsSyntax()).streamPartialValue]
  }

  static func enumExtensionExpansion(
    of node: AttributeSyntax,
    declaration: EnumDeclSyntax,
    type: some TypeSyntaxProtocol,
    in context: DiagnosticSink,
    expansionContext: some MacroExpansionContext
  ) throws -> [ExtensionDeclSyntax] {
    let rawKind = Self.enumRawKind(for: declaration)
    var keyDecodingStrategy = Self.argument(named: "keyDecodingStrategy", of: node)
    if let strategy = keyDecodingStrategy, !Self.hasGeneratedSchema(rawKind) {
      Self.diagnoseArgumentOnRawValueEnum(
        strategy, label: "keyDecodingStrategy",
        reason: "Its cases are read from values, not keys; write the raw value the stream sends.",
        context: context
      )
      keyDecodingStrategy = nil
    }
    let cases = Self.enumCases(
      in: declaration, rawKind: rawKind, keyDecodingStrategy: keyDecodingStrategy,
      context: context
    )
    Self.diagnoseUnsupportedRawType(in: declaration, rawKind: rawKind, context: context)
    if Self.argument(named: "partialMembers", of: node) != nil {
      Self.diagnosePartialMembersOnEnum(in: node, context: context)
    }
    var partialStrings = context.arguments(of: node).partialStrings ?? .streamString
    if let argument = Self.argument(named: "partialStrings", of: node),
      !Self.hasGeneratedSchema(rawKind)
    {
      Self.diagnoseArgumentOnRawValueEnum(
        argument, label: "partialStrings",
        reason: "Only associated values are stored in a partial, and it has none.",
        context: context
      )
      partialStrings = .streamString
    }
    let schemaCache = Self.argument(named: "schemaCache", of: node)
    if let schemaCache, !Self.hasGeneratedSchema(rawKind) {
      Self.diagnoseArgumentOnRawValueEnum(
        schemaCache, label: "schemaCache",
        reason: """
          Its partial is StreamString or the raw type itself, and neither has a generated schema \
          to cache.
          """,
        context: context
      )
    }
    if !cases.contains(where: \.isDefault), !Self.namesAnInitialValue(in: declaration) {
      Self.diagnoseMissingDefaultCase(in: declaration, context: context)
    }

    let generation = Self.enumGeneration(
      for: declaration, lexicalContext: expansionContext.lexicalContext, rawKind: rawKind,
      cases: cases, schemaCache: schemaCache, keyDecodingStrategy: keyDecodingStrategy,
      partialStrings: partialStrings
    )
    var members =
      Self.hasExistingPartial(in: declaration.memberBlock.members)
      ? MemberBlockItemListSyntax([]) : try generation.partialSyntax(in: expansionContext)
    members.append(contentsOf: Self.splitConversions(generation.conversionsSyntax()).rest)
    // Qualified type so nested enums extend `Outer.Inner`.
    return [
      try ExtensionDeclSyntax(
        "extension \(raw: type.trimmedDescription)\(raw: Self.conformanceClause(for: declaration))"
      ) {
        members
      }
    ]
  }

  static func enumGeneration(
    for declaration: EnumDeclSyntax,
    lexicalContext: [Syntax],
    rawKind: EnumRawKind,
    cases: [EnumCase],
    schemaCache: ExprSyntax? = nil,
    keyDecodingStrategy: ExprSyntax? = nil,
    partialStrings: StreamPartialStrings = .streamString
  ) -> StreamEnumGeneration {
    let representation: StreamEnumRepresentation =
      switch rawKind {
      case .string: .stringRawValue
      case .scalar(let rawType): .numericRawValue(TypeSyntax("\(raw: rawType)"))
      case .none: .caseKeyedObject
      }
    let generationCases = cases.map { enumCase in
      StreamParseableEnumCase(
        name: .identifier(enumCase.reference),
        explicitKeys: enumCase.explicitKeys,
        associatedValues: enumCase.associatedValues.map { value in
          StreamParseableField(
            name: value.isLabeled ? .identifier(value.label) : .wildcardToken(),
            type: value.type,
            // Positional `_0`, `_1`, ... are not converted by `Codable`.
            explicitKeys: value.isLabeled ? nil : [value.label],
            partialStrings: partialStrings
          )
        }
      )
    }
    return StreamEnumGeneration(
      diagnosedCases: generationCases,
      representation: representation,
      defaultCase: cases.first(where: \.isDefault).map { .identifier($0.reference) },
      configuration: StreamGenerationConfiguration(
        viewMode: .packageDefault,
        accessLevel: Self.generatedAccessLevel(for: declaration, lexicalContext: lexicalContext),
        schemaCache: schemaCache,
        keyDecodingStrategy: keyDecodingStrategy
      )
    )
  }
}

// MARK: - Diagnostics

extension StreamParseableMacro {
  // Syntactic check for `StreamInitializable` so missing fallbacks diagnose at the enum, not
  // inside the expansion.
  static func namesAnInitialValue(in declaration: EnumDeclSyntax) -> Bool {
    Self.inherits(declaration, named: "StreamInitializable")
      || declaration.memberBlock.members.contains { member in
        guard let function = member.decl.as(FunctionDeclSyntax.self) else { return false }
        return function.name.text == "streamInitialValue" && function.modifiers.contains(.static)
          && function.signature.parameterClause.parameters.isEmpty
      }
  }

  static func diagnoseMissingDefaultCase(
    in declaration: EnumDeclSyntax,
    context: DiagnosticSink
  ) {
    context.diagnose(
      Self.error(
        declaration.name,
        """
        @StreamParseable requires an enum to name a fallback case, because \
        'init(orInitial:)' has to produce one when the stream produced nothing this type \
        can represent. Mark a case with @StreamParseableDefault, or declare \
        'StreamInitializable' conformance on '\(declaration.name.text)' itself.
        """
      )
    )
  }
}

// MARK: - Self-referential payloads

extension StreamParseableMacro {
  // Syntactic self-reference check: any nested reference to the enum makes `Partial` recursively
  // contain itself.
  static func diagnoseSelfReferentialPayloads(
    _ declaration: EnumDeclSyntax,
    lexicalContext: [Syntax],
    in context: DiagnosticSink
  ) -> Bool {
    let names = Self.selfReferenceNames(for: declaration, lexicalContext: lexicalContext)
    var found = false
    for member in declaration.memberBlock.members {
      guard let caseDecl = member.decl.as(EnumCaseDeclSyntax.self) else { continue }
      for element in caseDecl.elements {
        for parameter in element.parameterClause?.parameters ?? [] {
          let finder = SelfReferenceFinder(names: names)
          finder.walk(parameter.type)
          guard finder.found else { continue }
          found = true
          context.diagnose(
            Self.error(
              parameter.type,
              """
              Case '\(StreamObjectGeneration.bareName(element.name))' has a payload that contains \
              '\(declaration.name.text)' itself. @StreamParseable does not support recursive \
              enums, because the generated 'Partial' would contain itself.
              """
            )
          )
        }
      }
    }
    return found
  }

  // Collects `Self`, bare name, and enclosing qualified spellings; skips the enum at index 0.
  static func selfReferenceNames(
    for declaration: EnumDeclSyntax,
    lexicalContext: [Syntax]
  ) -> Set<String> {
    let name = declaration.name.text
    var names: Set<String> = ["Self", name]
    var path = name
    for (index, node) in lexicalContext.enumerated() {
      if index == 0, node.as(EnumDeclSyntax.self)?.name.text == name { continue }
      let component: String
      if let type = node.as(ExtensionDeclSyntax.self) {
        component = type.extendedType.trimmedDescription
      } else if node.is(StructDeclSyntax.self) || node.is(EnumDeclSyntax.self)
        || node.is(ClassDeclSyntax.self) || node.is(ActorDeclSyntax.self),
        let named = node.asProtocol(NamedDeclSyntax.self)
      {
        component = named.name.text
      } else {
        // Local types inside functions or closures have no qualified spelling.
        break
      }
      path = component + "." + path
      names.insert(path)
    }
    return names
  }
}

// Walks type arguments/wrappers but not member-type bases (`E.Kind` is nested, not `E`).
private final class SelfReferenceFinder: SyntaxVisitor {
  let names: Set<String>
  var found = false

  init(names: Set<String>) {
    self.names = names
    super.init(viewMode: .sourceAccurate)
  }

  override func visit(_ node: IdentifierTypeSyntax) -> SyntaxVisitorContinueKind {
    if self.names.contains(node.name.text) { self.found = true }
    return .visitChildren
  }

  override func visit(_ node: MemberTypeSyntax) -> SyntaxVisitorContinueKind {
    if self.names.contains("\(node.baseType.trimmedDescription).\(node.name.text)") {
      self.found = true
    }
    if let arguments = node.genericArgumentClause { self.walk(arguments) }
    return .skipChildren
  }
}

extension StreamParseableMacro {
  static func diagnoseNonLiteralRawValue(
    in element: EnumCaseElementSyntax,
    context: DiagnosticSink
  ) {
    context.diagnose(
      Self.error(
        element,
        """
        @StreamParseable requires a string literal raw value. Case '\(element.name.text)' \
        declares one the macro cannot read, so it has no text to match against.
        """
      )
    )
  }

  // Raw values with an unrecognized raw type would silently lower as a case-keyed object.
  static func diagnoseUnsupportedRawType(
    in declaration: EnumDeclSyntax,
    rawKind: EnumRawKind,
    context: DiagnosticSink
  ) {
    guard case .none = rawKind else { return }
    let hasRawValues = declaration.memberBlock.members.contains { member in
      member.decl.as(EnumCaseDeclSyntax.self)?.elements.contains { $0.rawValue != nil } ?? false
    }
    guard hasRawValues, let inherited = declaration.inheritanceClause?.inheritedTypes.first else {
      return
    }
    context.diagnose(
      Self.error(
        inherited,
        """
        @StreamParseable does not support '\(inherited.type.trimmedDescription)' as a raw \
        value type. Supported raw types are String and the standard integer and floating \
        point types; an enum with no raw type parses Codable's case-name-keyed object form.
        """
      )
    )
  }

  static func diagnoseAmbiguousDefaultCase(
    in caseDecl: EnumCaseDeclSyntax,
    context: DiagnosticSink
  ) {
    context.diagnose(
      Self.error(
        caseDecl,
        """
        @StreamParseableDefault must mark a single case. This declaration names \
        \(caseDecl.elements.count).
        """
      )
    )
  }

  static func diagnoseDuplicateDefaultCase(
    in caseDecl: EnumCaseDeclSyntax,
    context: DiagnosticSink
  ) {
    context.diagnose(
      Self.error(
        caseDecl,
        "@StreamParseableDefault is already declared on an earlier case."
      )
    )
  }

  static func hasGeneratedSchema(_ rawKind: EnumRawKind) -> Bool {
    if case .none = rawKind { return true }
    return false
  }

  static func diagnoseArgumentOnRawValueEnum(
    _ argument: ExprSyntax,
    label: String,
    reason: String,
    context: DiagnosticSink
  ) {
    context.diagnose(
      Self.error(
        argument,
        "@StreamParseable(\(label):) does not apply to an enum with a raw type. \(reason)"
      )
    )
  }

  static func diagnosePartialMembersOnEnum(
    in node: AttributeSyntax,
    context: DiagnosticSink
  ) {
    context.diagnose(
      Self.error(
        node,
        """
        @StreamParseable(partialMembers:) does not apply to an enum. An enum's partial has a \
        fixed shape: absence is what says a case did not arrive, so its members are always \
        optional.
        """
      )
    )
  }
}
