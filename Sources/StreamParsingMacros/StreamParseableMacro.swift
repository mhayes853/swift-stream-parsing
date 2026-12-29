import SwiftDiagnostics
import SwiftParser
import StreamParsingMacroSupport
import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

// Both macro roles read the same declaration; only the extension role gets a live sink to avoid
// duplicate diagnostics.
struct DiagnosticSink {
  private let emit: ((Diagnostic) -> Void)?

  init(_ context: some MacroExpansionContext) {
    self.emit = { context.diagnose($0) }
  }

  init() {
    self.emit = nil
  }

  func diagnose(_ diagnostic: Diagnostic) {
    self.emit?(diagnostic)
  }

  func arguments(of attribute: AttributeSyntax) -> StreamMacroArguments {
    let arguments = StreamMacroArguments(parsing: attribute)
    for error in arguments.errors {
      self.diagnose(error.diagnostic)
    }
    return arguments
  }
}

public enum StreamParseableMacro: ExtensionMacro, MemberMacro {
  public static func expansion(
    of node: AttributeSyntax,
    providingMembersOf declaration: some DeclGroupSyntax,
    conformingTo protocols: [TypeSyntax],
    in context: some MacroExpansionContext
  ) throws -> [DeclSyntax] {
    let sink = DiagnosticSink()
    if let enumDecl = declaration.as(EnumDeclSyntax.self) {
      // Mirror every extension-role decline so `streamPartialValue` doesn't add a spurious
      // "cannot find type 'Partial'" error.
      guard enumDecl.genericParameterClause == nil,
        !Self.diagnoseGenericContext(enumDecl, lexicalContext: context.lexicalContext, in: sink),
        !Self.isIndirect(enumDecl),
        !Self.diagnoseSelfReferentialPayloads(
          enumDecl, lexicalContext: context.lexicalContext, in: sink
        )
      else { return [] }
      return try Self.enumMemberExpansion(
        declaration: enumDecl, lexicalContext: context.lexicalContext,
        partialStrings: sink.arguments(of: node).partialStrings ?? .streamString, in: sink
      )
    }
    let structDecl = try Self.requireStructDecl(declaration: declaration)
    guard !Self.hasExistingStreamPartialValue(in: structDecl.memberBlock.members) else {
      return []
    }
    let properties = Self.storedProperties(
      in: structDecl, partialStrings: sink.arguments(of: node).partialStrings ?? .streamString,
      context: sink
    )
    // `partialMembers` does not affect `streamPartialValue`.
    return [
      try Self.conversions(
        for: properties,
        accessLevel: Self.generatedAccessLevel(
          for: structDecl, lexicalContext: context.lexicalContext
        ),
        membersMode: .optional
      )
      .streamPartialValue
    ]
  }

  public static func expansion(
    of node: AttributeSyntax,
    attachedTo declaration: some DeclGroupSyntax,
    providingExtensionsOf type: some TypeSyntaxProtocol,
    conformingTo protocols: [TypeSyntax],
    in context: some MacroExpansionContext
  ) throws -> [ExtensionDeclSyntax] {
    let sink = DiagnosticSink(context)
    if let enumDecl = declaration.as(EnumDeclSyntax.self) {
      guard !Self.diagnoseGenericParameters(enumDecl.genericParameterClause, in: sink),
        !Self.diagnoseGenericContext(enumDecl, lexicalContext: context.lexicalContext, in: sink),
        !Self.diagnoseIndirectEnum(enumDecl, in: sink),
        !Self.diagnoseSelfReferentialPayloads(
          enumDecl, lexicalContext: context.lexicalContext, in: sink
        )
      else {
        return []
      }
      return try Self.enumExtensionExpansion(
        of: node, declaration: enumDecl, type: type, in: sink, expansionContext: context
      )
    }
    let structDecl = try Self.requireStructDecl(declaration: declaration)
    let genericParameters = Self.genericParameters(
      of: structDecl, lexicalContext: context.lexicalContext
    )

    // Qualified name so nested types extend `Outer.Inner`.
    let typeName = type.trimmedDescription
    let arguments = sink.arguments(of: node)
    let properties = Self.storedProperties(
      in: structDecl, keyDecodingStrategy: arguments.keyDecodingStrategy,
      partialStrings: arguments.partialStrings ?? .streamString, context: sink
    )
    let hasExistingPartial = Self.hasExistingPartial(in: structDecl.memberBlock.members)
    let accessLevel = Self.generatedAccessLevel(
      for: structDecl, lexicalContext: context.lexicalContext
    )
    let membersMode = arguments.partialMembers ?? .optional
    let conformance = Self.conformanceClause(for: structDecl)
    var conversionMembers = try Self.conversions(
      for: properties,
      accessLevel: accessLevel,
      membersMode: membersMode
    )
    .rest
    conversionMembers[conversionMembers.startIndex].leadingTrivia = []
    let conversionSource = conversionMembers.indented(by: .spaces(2)).description

    // Hand-written `Partial` still gets generated conversions.
    if hasExistingPartial {
      return [
        try ExtensionDeclSyntax(
          """
          extension \(raw: typeName)\(raw: conformance) {
            \(raw: conversionSource)
          }
          """
        )
      ]
    }

    let partialStruct = try Self.objectGeneration(
      for: properties,
      accessLevel: accessLevel,
      membersMode: membersMode,
      genericParameters: genericParameters,
      schemaCache: arguments.schemaCache,
      keyDecodingStrategy: arguments.keyDecodingStrategy
    )
    .structDeclarationSyntax(in: context)
    return [
      try ExtensionDeclSyntax(
        """
        extension \(raw: typeName)\(raw: conformance) {
          \(partialStruct)

          \(raw: conversionSource)
        }
        """
      )
    ]
  }
}

extension StreamParseableMacro {
  private static func requireStructDecl(
    declaration: some DeclGroupSyntax
  ) throws -> StructDeclSyntax {
    guard let structDecl = declaration.as(StructDeclSyntax.self) else {
      throw MacroExpansionErrorMessage(
        "@StreamParseable can only be applied to struct or enum declarations."
      )
    }
    return structDecl
  }

  // Any named decl (not just struct): enums emit typealiases, and any hand-written `Partial` must
  // suppress generation.
  static func hasExistingPartial(in members: MemberBlockItemListSyntax) -> Bool {
    members.contains { $0.decl.asProtocol(NamedDeclSyntax.self)?.name.text == "Partial" }
  }

  // Checked on the declaration rather than `conformingTo:` because direct macro tests don't
  // populate `conformingTo:`.
  static func conformanceClause(for declaration: some DeclGroupSyntax) -> String {
    Self.inherits(declaration, named: "StreamParseable") ? "" : ": \(TypeSyntax.streamParseable)"
  }

  static func inherits(_ declaration: some DeclGroupSyntax, named name: String) -> Bool {
    declaration.inheritanceClause?.inheritedTypes
      .contains { Self.lastComponent(of: $0.type) == name } ?? false
  }

  static func error(_ node: some SyntaxProtocol, _ message: String) -> Diagnostic {
    Diagnostic(node: node, message: MacroExpansionErrorMessage(message))
  }

  // Enum lowerings emit `static let`s, which generic types reject; structs use generic lowering.
  static func diagnoseGenericParameters(
    _ clause: GenericParameterClauseSyntax?,
    in context: DiagnosticSink
  ) -> Bool {
    guard let clause else { return false }
    context.diagnose(
      Self.error(clause, "@StreamParseable does not support generic types.")
    )
    return true
  }

  // Same limit for enums nested in generic types.
  static func diagnoseGenericContext(
    _ declaration: EnumDeclSyntax,
    lexicalContext: [Syntax],
    in context: DiagnosticSink
  ) -> Bool {
    guard !Self.enclosingGenericParameters(lexicalContext, skipping: declaration.name.text).isEmpty
    else { return false }
    context.diagnose(
      Self.error(
        declaration.name,
        "@StreamParseable does not support enums nested in generic types."
      )
    )
    return true
  }

  // Extensions of generic types don't spell parameters syntactically, so nested types there expand
  // as concrete.
  static func genericParameters(
    of declaration: StructDeclSyntax,
    lexicalContext: [Syntax]
  ) -> [TokenSyntax] {
    let own = declaration.genericParameterClause?.parameters.map(\.name.trimmed) ?? []
    return own + Self.enclosingGenericParameters(lexicalContext, skipping: declaration.name.text)
  }

  // Skips the declaration itself if it appears at index 0.
  static func enclosingGenericParameters(
    _ lexicalContext: [Syntax],
    skipping name: String
  ) -> [TokenSyntax] {
    var parameters = [TokenSyntax]()
    for (index, node) in lexicalContext.enumerated() {
      if index == 0, node.asProtocol(NamedDeclSyntax.self)?.name.text == name { continue }
      let clause: GenericParameterClauseSyntax?
      if let type = node.as(StructDeclSyntax.self) {
        clause = type.genericParameterClause
      } else if let type = node.as(EnumDeclSyntax.self) {
        clause = type.genericParameterClause
      } else if let type = node.as(ClassDeclSyntax.self) {
        clause = type.genericParameterClause
      } else if let type = node.as(ActorDeclSyntax.self) {
        clause = type.genericParameterClause
      } else {
        continue
      }
      parameters += clause?.parameters.map(\.name.trimmed) ?? []
    }
    return parameters
  }

  static func isIndirect(_ declaration: EnumDeclSyntax) -> Bool {
    declaration.modifiers.contains(.indirect)
      || declaration.memberBlock.members.contains {
        $0.decl.as(EnumCaseDeclSyntax.self)?.modifiers.contains(.indirect) ?? false
      }
  }

  static func diagnoseIndirectEnum(
    _ declaration: EnumDeclSyntax,
    in context: DiagnosticSink
  ) -> Bool {
    guard Self.isIndirect(declaration) else { return false }
    context.diagnose(
      Self.error(
        declaration.name,
        """
        @StreamParseable does not support indirect enums, because a recursive case's payload \
        would nest 'Partial' inside itself.
        """
      )
    )
    return true
  }

  static func lastComponent(of type: some TypeSyntaxProtocol) -> String {
    if let member = type.as(MemberTypeSyntax.self) { return member.name.text }
    if let identifier = type.as(IdentifierTypeSyntax.self) { return identifier.name.text }
    return type.trimmedDescription
  }

  static func hasExistingStreamPartialValue(
    in members: MemberBlockItemListSyntax
  ) -> Bool {
    members.contains { member in
      guard let variableDecl = member.decl.as(VariableDeclSyntax.self),
        !variableDecl.modifiers.contains(.static)
      else { return false }
      return variableDecl.bindings.contains {
        $0.pattern.as(IdentifierPatternSyntax.self)?.identifier.text == "streamPartialValue"
      }
    }
  }

  // Emit `streamPartialValue` via member role and initializers via extension so the memberwise
  // initializer survives.
  static func splitConversions(
    _ members: MemberBlockItemListSyntax
  ) -> (streamPartialValue: DeclSyntax, rest: MemberBlockItemListSyntax) {
    var streamPartialValue = members.first!.decl
    streamPartialValue.trailingTrivia = []
    return (streamPartialValue, MemberBlockItemListSyntax(members.dropFirst()))
  }

  static func objectGeneration(
    for properties: [StoredProperty],
    accessLevel: StreamGeneratedAccessLevel,
    membersMode: StreamPartialMembers,
    genericParameters: [TokenSyntax] = [],
    schemaCache: ExprSyntax? = nil,
    keyDecodingStrategy: ExprSyntax? = nil
  ) -> StreamObjectGeneration {
    let fields = properties.compactMap { property -> StreamParseableField? in
      guard !property.isIgnored else { return nil }
      return StreamParseableField(
        name: .identifier(property.name),
        type: property.type,
        explicitKeys: property.explicitKeys,
        initialCapacity: property.initialCapacity.map {
          ExprSyntax(IntegerLiteralExprSyntax(literal: .integerLiteral(String($0))))
        },
        completedConversion: property.completedConversion.map { TypeSyntax(stringLiteral: $0) },
        partialStrings: property.partialStrings,
        defaultValue: property.defaultExpression.map { ExprSyntax("\(raw: $0)") }
      )
    }
    return StreamObjectGeneration(
      diagnosedFields: fields,
      partialMembers: membersMode,
      configuration: StreamGenerationConfiguration(
        viewMode: .packageDefault,
        accessLevel: accessLevel,
        inlining: .automatic,
        genericParameters: genericParameters,
        schemaCache: schemaCache,
        keyDecodingStrategy: keyDecodingStrategy
      )
    )
  }

  // Recovery plan from `diagnosedFields:`; missing converted defaults are already diagnosed.
  static func conversions(
    for properties: [StoredProperty],
    accessLevel: StreamGeneratedAccessLevel,
    membersMode: StreamPartialMembers
  ) throws -> (streamPartialValue: DeclSyntax, rest: MemberBlockItemListSyntax) {
    // Only the host knows member visibility; properties less visible than the type block `@inlinable`.
    let readable = properties.allSatisfy {
      $0.isIgnored || $0.isReadableInline(from: accessLevel)
    }
    return Self.splitConversions(
      try Self.objectGeneration(for: properties, accessLevel: accessLevel, membersMode: membersMode)
        .conversionsSyntax(
          unparsedMembers: properties
            .filter { $0.isIgnored && !$0.hasDefaultValue }
            .map { StreamUnparsedMember(name: .identifier($0.name)) },
          partialValueInlining: readable ? nil : .never
        )
    )
  }

  // Reads getter access (`open` -> `public`); ignores `private(set)` modifiers.
  static func declaredAccess(of modifiers: DeclModifierListSyntax) -> String {
    for modifier in modifiers where modifier.detail == nil {
      switch modifier.name.tokenKind {
      case .keyword(.public), .keyword(.open): return "public"
      case .keyword(.package): return "package"
      case .keyword(.fileprivate): return "fileprivate"
      case .keyword(.private): return "private"
      default: continue
      }
    }
    return "internal"
  }

  // Generated members match conformance visibility; `private` types use `internal`.
  static func generatedAccessLevel(
    for modifiers: DeclModifierListSyntax
  ) -> StreamGeneratedAccessLevel {
    switch Self.declaredAccess(of: modifiers) {
    case "public": .public
    case "package": .package
    case "fileprivate": .fileprivate
    default: .internal
    }
  }

  // Unannotated types directly inside an access-modified extension inherit that extension's access.
  static func generatedAccessLevel(
    for declaration: some DeclGroupSyntax & NamedDeclSyntax,
    lexicalContext: [Syntax]
  ) -> StreamGeneratedAccessLevel {
    guard !Self.hasExplicitAccess(declaration.modifiers),
      let enclosing = Self.enclosingContext(lexicalContext, skipping: declaration.name.text)?
        .as(ExtensionDeclSyntax.self)
    else {
      return Self.generatedAccessLevel(for: declaration.modifiers)
    }
    return Self.generatedAccessLevel(for: enclosing.modifiers)
  }

  // Getter access only; `private(set)` does not count.
  private static func hasExplicitAccess(_ modifiers: DeclModifierListSyntax) -> Bool {
    modifiers.contains { modifier in
      guard modifier.detail == nil else { return false }
      switch modifier.name.tokenKind {
      case .keyword(.public), .keyword(.open), .keyword(.package), .keyword(.internal),
        .keyword(.fileprivate), .keyword(.private):
        return true
      default:
        return false
      }
    }
  }

  private static func enclosingContext(_ lexicalContext: [Syntax], skipping name: String) -> Syntax? {
    for (index, node) in lexicalContext.enumerated() {
      if index == 0, node.asProtocol(NamedDeclSyntax.self)?.name.text == name { continue }
      return node
    }
    return nil
  }
}

extension DeclModifierListSyntax {
  func contains(_ keyword: Keyword) -> Bool {
    self.contains { $0.name.tokenKind == .keyword(keyword) }
  }
}

// MARK: - StoredProperty

extension StreamParseableMacro {
  struct StoredProperty {
    // Bare name (no backticks): default JSON key and stem for generated identifiers.
    let name: String
    let type: TypeSyntax
    // `nil` uses `name`, converted by `keyDecodingStrategy`.
    let explicitKeys: [String]?
    let initialCapacity: Int?
    let isIgnored: Bool
    // Used to check whether `@inlinable` members may read this property.
    let access: String
    let isUsableFromInline: Bool
    let completedConversion: String?
    let partialStrings: StreamPartialStrings
    let defaultExpression: String?

    // Properties with defaults are already initialized (and `let`s cannot be reassigned).
    var hasDefaultValue: Bool { self.defaultExpression != nil }

    func isReadableInline(from typeAccess: StreamGeneratedAccessLevel) -> Bool {
      if self.isUsableFromInline { return true }
      switch self.access {
      case "public": return true
      case "package": return typeAccess == .package
      default: return false
      }
    }
  }

  private static func storedProperties(
    in declaration: StructDeclSyntax,
    keyDecodingStrategy: ExprSyntax? = nil,
    partialStrings: StreamPartialStrings,
    context: DiagnosticSink
  ) -> [StoredProperty] {
    var properties = [StoredProperty]()
    var seenKeys = Set<String>()
    for member in declaration.memberBlock.members {
      guard let variableDecl = member.decl.as(VariableDeclSyntax.self) else {
        continue
      }
      let declared = self.storedProperties(
        from: variableDecl, partialStrings: partialStrings, context: context
      )
      // Swift does not warn on duplicate integer switch cases with `where` clauses, so check here.
      for property in declared where !property.isIgnored {
        for name in property.explicitKeys ?? [property.name] {
          Self.claimKey(
            of: name, converting: property.explicitKeys == nil, by: keyDecodingStrategy, in: &seenKeys,
            claimant: "property", at: variableDecl, context: context
          )
        }
      }
      properties.append(contentsOf: declared)
    }
    return properties
  }

  private static func storedProperties(
    from variableDecl: VariableDeclSyntax,
    partialStrings: StreamPartialStrings,
    context: DiagnosticSink
  ) -> [StoredProperty] {
    if variableDecl.modifiers.contains(.static) {
      self.diagnoseUnsupportedStreamParseableMember(
        in: variableDecl,
        message: "Static properties are not parsed by @StreamParseable.",
        context: context
      )
      return []
    }
    // Lazy properties mutate on read, so non-mutating `streamPartialValue` cannot access them.
    if variableDecl.modifiers.contains(.lazy) {
      self.diagnoseUnsupportedStreamParseableMember(
        in: variableDecl,
        message: "Lazy properties are not parsed by @StreamParseable.",
        context: context
      )
      return []
    }

    var properties = [StoredProperty]()
    let bindings = Array(variableDecl.bindings)
    // Initialized `let`s are omitted from `Partial`, so diagnose `@StreamParseableMember` on them.
    if variableDecl.bindingSpecifier.tokenKind == .keyword(.let),
      bindings.allSatisfy({ $0.initializer != nil }),
      Self.attribute(named: "StreamParseableIgnored", in: variableDecl.attributes) == nil
    {
      self.diagnoseUnsupportedStreamParseableMember(
        in: variableDecl,
        message: """
          A 'let' with an initial value is not parsed; make it 'var' or remove \
          @StreamParseableMember.
          """,
        context: context
      )
    }
    for (index, binding) in bindings.enumerated() {
      if self.isComputedProperty(binding) {
        self.diagnoseUnsupportedStreamParseableMember(
          in: variableDecl,
          message: "Only stored properties are supported.",
          context: context
        )
        continue
      }

      // Reject tuple bindings (except initialized `let`s, which are omitted from `Partial`).
      guard let identifierPattern = binding.pattern.as(IdentifierPatternSyntax.self) else {
        let isInitializedLet =
          variableDecl.bindingSpecifier.tokenKind == .keyword(.let) && binding.initializer != nil
        if !isInitializedLet {
          context.diagnose(
            Self.error(binding.pattern, "Stored properties must bind a single name.")
          )
        }
        continue
      }

      guard let type = Self.declaredType(ofBindingAt: index, in: bindings) else {
        context.diagnose(Self.error(binding, "Stored properties must declare an explicit type."))
        continue
      }

      properties.append(
        self.storedProperty(
          from: variableDecl,
          propertyName: StreamObjectGeneration.bareName(identifierPattern.identifier),
          type: type,
          defaultExpression: binding.initializer?.value.trimmedDescription,
          partialStrings: partialStrings,
          context: context
        )
      )
    }
    return properties
  }

  // Resolves shared trailing type annotations like `var a, b: Int` (stops if any binding has an
  // initializer or non-identifier pattern).
  private static func declaredType(
    ofBindingAt index: Int,
    in bindings: [PatternBindingSyntax]
  ) -> TypeSyntax? {
    if let type = bindings[index].typeAnnotation?.type { return type }
    guard bindings[index].initializer == nil else { return nil }
    for binding in bindings[(index + 1)...] {
      guard binding.pattern.is(IdentifierPatternSyntax.self) else { return nil }
      if let type = binding.typeAnnotation?.type {
        return binding.initializer == nil ? type : nil
      }
      guard binding.initializer == nil else { return nil }
    }
    return nil
  }

  private static func storedProperty(
    from variableDecl: VariableDeclSyntax,
    propertyName: String,
    type: TypeSyntax,
    defaultExpression: String?,
    partialStrings typePartialStrings: StreamPartialStrings,
    context: DiagnosticSink
  ) -> StoredProperty {
    let hasDefaultValue = defaultExpression != nil
    let hasIgnoredAttribute =
      Self.attribute(named: "StreamParseableIgnored", in: variableDecl.attributes) != nil
    // Initialized `let`s cannot be reassigned, so omit them from `Partial` as `Codable` does.
    let isImmutable = variableDecl.bindingSpecifier.tokenKind == .keyword(.let)
    let isIgnored = hasIgnoredAttribute || (isImmutable && hasDefaultValue)
    if hasIgnoredAttribute,
      let attribute = Self.attribute(named: "StreamParseableMember", in: variableDecl.attributes)
    {
      context.diagnose(
        Self.error(
          attribute,
          "@StreamParseableMember and @StreamParseableIgnored cannot be applied to the same property."
        )
      )
    }

    let members = Self.memberAttributes(in: variableDecl.attributes, context: context)
    let explicitKeyNames = isIgnored ? nil : Self.explicitKeyNames(in: members)
    let capacity =
      isIgnored
      ? nil
      : Self.memberArgument(
        named: "initialCapacity",
        of: members,
        repeated: "@StreamParseableMember(initialCapacity:) can only be specified once per property.",
        context: context
      )?.arguments.initialCapacity
    if hasIgnoredAttribute, !hasDefaultValue, !type.streamIsOptional {
      context.diagnose(
        Self.error(
          variableDecl,
          """
          Ignored property '\(propertyName)' must be optional or have a default value. \
          It is absent from 'Partial', so the generated initializer has nothing to set it from.
          """
        )
      )
    }
    let conversion = Self.memberArgument(
      named: "completedConversion",
      of: members,
      repeated: "@StreamParseableMember(completedConversion:) can only be specified once per property.",
      context: context
    )?.arguments.completedConversion?.trimmedDescription
    let memberPartialStrings =
      isIgnored
      ? nil
      : Self.memberPartialStrings(
        of: members, in: variableDecl, type: type, hasConversion: conversion != nil,
        context: context
      )
    if conversion != nil, !isIgnored {
      if capacity != nil {
        context.diagnose(Self.error(variableDecl, "initialCapacity: is not supported with completedConversion:."))
      }
      if !type.streamIsOptional, defaultExpression == nil {
        context.diagnose(Self.error(variableDecl, "A nonoptional converted member requires an explicit default for init(orInitial:)."))
      }
    }
    return StoredProperty(
      name: propertyName,
      type: type,
      explicitKeys: explicitKeyNames,
      initialCapacity: capacity,
      isIgnored: isIgnored,
      access: Self.declaredAccess(of: variableDecl.modifiers),
      isUsableFromInline: Self.attribute(named: "usableFromInline", in: variableDecl.attributes) != nil,
      completedConversion: conversion,
      partialStrings: memberPartialStrings ?? typePartialStrings,
      defaultExpression: defaultExpression
    )
  }

  // Reject beside `completedConversion:` and warn when the spelled type has no `String` leaf.
  private static func memberPartialStrings(
    of members: [MemberAttribute],
    in variableDecl: VariableDeclSyntax,
    type: TypeSyntax,
    hasConversion: Bool,
    context: DiagnosticSink
  ) -> StreamPartialStrings? {
    guard
      let member = Self.memberArgument(
        named: "partialStrings",
        of: members,
        repeated: "@StreamParseableMember(partialStrings:) can only be specified once per property.",
        context: context
      ),
      let storage = member.arguments.partialStrings
    else { return nil }
    if hasConversion {
      context.diagnose(
        Self.error(variableDecl, "partialStrings: is not supported with completedConversion:.")
      )
    } else if !StreamObjectGeneration.containsStringLeaf(type) {
      context.diagnose(
        Diagnostic(
          node: member.attribute,
          message: MacroExpansionWarningMessage(
            """
            partialStrings: has no effect, because '\(type.trimmedDescription)' does not spell \
            String. The macro reads the type as written and cannot see through an alias.
            """
          )
        )
      )
    }
    return storage
  }

  private static func diagnoseUnsupportedStreamParseableMember(
    in variableDecl: VariableDeclSyntax,
    message: String,
    context: DiagnosticSink
  ) {
    guard let attribute = Self.attribute(named: "StreamParseableMember", in: variableDecl.attributes)
    else { return }
    context.diagnose(Self.error(attribute, message))
  }

  private static func isComputedProperty(_ binding: PatternBindingSyntax) -> Bool {
    guard let accessorBlock = binding.accessorBlock else { return false }
    switch accessorBlock.accessors {
    case .getter:
      return true
    case .accessors(let accessors):
      for accessor in accessors {
        switch accessor.accessorSpecifier.tokenKind {
        case .keyword(.get), .keyword(.set):
          return true
        default:
          continue
        }
      }
      return false
    }
  }

  struct MemberAttribute {
    let attribute: AttributeSyntax
    let arguments: StreamMacroArguments
  }

  // Parse each attribute once so invalid arguments diagnose only once.
  static func memberAttributes(
    in attributes: AttributeListSyntax,
    context: DiagnosticSink
  ) -> [MemberAttribute] {
    Self.attributes(named: "StreamParseableMember", in: attributes).map {
      MemberAttribute(attribute: $0, arguments: context.arguments(of: $0))
    }
  }

  static func explicitKeyNames(in members: [MemberAttribute]) -> [String]? {
    let names = members.flatMap { $0.arguments.explicitKeys ?? [] }
    return names.isEmpty ? nil : names
  }

  // Runtime-converted keys are checked when the schema table is built.
  static func claimKey(
    of name: String,
    converting: Bool,
    by strategy: ExprSyntax?,
    in seen: inout Set<String>,
    noun: String = "Key",
    claimant: String,
    at node: some SyntaxProtocol,
    context: DiagnosticSink
  ) {
    guard let key = converting ? StreamDecodedKey(converting: name, by: strategy).knownKey : name,
      !seen.insert(key).inserted
    else { return }
    let origin = key == name ? "" : " (converted from '\(name)')"
    context.diagnose(
      Self.error(node, "\(noun) '\(key)'\(origin) is already claimed by another \(claimant).")
    )
  }

  // First attribute specifying `name:` (explicit `nil` counts as unwritten).
  private static func memberArgument(
    named name: String,
    of members: [MemberAttribute],
    repeated: String,
    context: DiagnosticSink
  ) -> MemberAttribute? {
    var found: MemberAttribute?
    for member in members {
      guard let expression = Self.argument(named: name, of: member.attribute),
        !expression.is(NilLiteralExprSyntax.self)
      else { continue }
      guard found == nil else {
        context.diagnose(Self.error(member.attribute, repeated))
        continue
      }
      found = member
    }
    return found
  }

  // Takes `AttributeListSyntax` so enum cases can reuse it.
  static func attributes(named name: String, in attributes: AttributeListSyntax) -> [AttributeSyntax] {
    attributes
      .compactMap { $0.as(AttributeSyntax.self) }
      .filter { $0.attributeName.trimmedDescription == name }
  }

  static func attribute(named name: String, in attributes: AttributeListSyntax) -> AttributeSyntax? {
    Self.attributes(named: name, in: attributes).first
  }

  static func argument(named name: String, of attribute: AttributeSyntax) -> ExprSyntax? {
    attribute.arguments?.as(LabeledExprListSyntax.self)?
      .first { $0.label?.text == name }?.expression
  }
}
