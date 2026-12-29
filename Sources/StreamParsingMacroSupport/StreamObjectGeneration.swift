import SwiftBasicFormat
import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

// Generated declarations reference `StreamParsing` symbols; host files must `import StreamParsing`.

extension TokenSyntax {
  public static var streamView: Self { Self.identifier("View") }
  public static var streamPartial: Self { Self.identifier("Partial") }
}

extension TypeSyntax {
  public static var streamParseable: Self { "StreamParsingCore.StreamParseable" }
  public static var streamParseableObject: Self { "StreamParsingCore.StreamParseableObject" }
  public static var streamInitializable: Self { "StreamParsingCore.StreamInitializable" }
}

/// Ownership model emitted for a stream view.
public enum StreamViewMode: Hashable, Sendable {
  /// Compiler-checked, nonescapable view.
  case lifetime
  /// `@unsafe` pointer-backed view.
  case unsafe

  public static var packageDefault: Self {
    #if LifetimeView
      .lifetime
    #else
      .unsafe
    #endif
  }
}

/// Initial representation of required properties in partial storage: optional (`nil`) or stream-initialized.
public enum StreamPartialMembers: Hashable, Sendable {
  case optional
  case initialValue

}

/// Storage used for a field's `String` leaves in partial storage.
public enum StreamPartialStrings: Hashable, Sendable {
  case streamString
  /// Swift `String` directly; enclosing containers remain `StreamArray` and `StreamDictionary`.
  case string
}

private enum StreamApplyOperation: Hashable, Sendable {
  case string
  case number
  case boolean
  case null
}

/// Access level for generated declarations.
public enum StreamGeneratedAccessLevel: Hashable, Sendable {
  case `internal`
  case `fileprivate`
  case package
  case `public`

}

/// Policy for `@inlinable` on generated declarations.
public enum StreamInliningMode: Hashable, Sendable {
  /// Inline when access is `public` or `package`.
  case automatic
  /// Always inline; requires `public` or `package` access.
  case always
  case never
}

/// Type names shared by generated partial and view declarations.
public struct StreamGeneratedNames: Sendable {
  public var partialType: TokenSyntax
  public var viewType: TokenSyntax

  public init(partialType: TokenSyntax = .streamPartial, viewType: TokenSyntax = .streamView) {
    self.partialType = partialType
    self.viewType = viewType
  }
}

func streamParsedMembers(_ source: String) -> MemberBlockItemListSyntax {
  guard !source.allSatisfy(\.isWhitespace) else {
    return MemberBlockItemListSyntax([])
  }
  var parsed = try! StructDeclSyntax("struct _StreamGenerated {\n\(raw: source)\n}")
    .memberBlock.members
  if let firstIndex = parsed.indices.first {
    parsed[firstIndex].leadingTrivia = Trivia(
      pieces: parsed[firstIndex].leadingTrivia.drop(while: \.isWhitespace)
    )
  }
  return parsed
}

/// Options shared across partial, view, and conversion generation.
public struct StreamGenerationConfiguration: Sendable {
  public var viewMode: StreamViewMode
  public var accessLevel: StreamGeneratedAccessLevel
  public var inlining: StreamInliningMode
  public var names: StreamGeneratedNames
  /// Generic parameters in scope for `Partial` (the host's own and any enclosing types').
  /// Non-empty lists omit `Sendable` on `Partial` and route generic fields from their schemas.
  public var genericParameters: [TokenSyntax]
  /// `StreamSchemaCache` expression for the generated schema, or `nil` for `.shared`.
  /// Evaluated inside `Partial` (`Self` names `Partial`); must be `public` or `@usableFromInline`
  /// when `streamSchema` is `@inlinable`.
  public var schemaCache: ExprSyntax?
  /// `StreamKeyDecodingStrategy` expression for fields without `explicitKeys`, or `nil` for raw names.
  /// Built-in member spellings resolve at macro expansion; other expressions run at schema build
  /// and should not reference `Self`. Ignored by raw-value enums.
  public var keyDecodingStrategy: ExprSyntax?

  public init(
    viewMode: StreamViewMode = .packageDefault,
    accessLevel: StreamGeneratedAccessLevel = .internal,
    inlining: StreamInliningMode = .automatic,
    names: StreamGeneratedNames = StreamGeneratedNames(),
    genericParameters: [TokenSyntax] = [],
    schemaCache: ExprSyntax? = nil,
    keyDecodingStrategy: ExprSyntax? = nil
  ) {
    self.viewMode = viewMode
    self.accessLevel = accessLevel
    self.inlining = inlining
    self.names = names
    self.genericParameters = genericParameters
    self.schemaCache = schemaCache
    self.keyDecodingStrategy = keyDecodingStrategy
  }

  var accessPrefix: String {
    switch self.accessLevel {
    case .internal: ""
    case .fileprivate: "fileprivate "
    case .package: "package "
    case .public: "public "
    }
  }

  func isInlinable(_ inlining: StreamInliningMode) -> Bool {
    switch inlining {
    case .automatic: self.accessLevel == .public || self.accessLevel == .package
    case .always: true
    case .never: false
    }
  }

  func inlinableAttribute(_ inlining: StreamInliningMode? = nil) -> String {
    self.isInlinable(inlining ?? self.inlining) ? "@inlinable " : ""
  }
}

extension StreamViewMode {
  var viewConstraints: String { self == .lifetime ? "~Copyable, ~Escapable" : "~Copyable" }
  var unsafeAttribute: String { self == .unsafe ? "@unsafe " : "" }

  func lifetimeAttribute(borrowing source: String, indentation: String = "") -> String {
    self == .lifetime ? "@_lifetime(borrow \(source))\n\(indentation)" : ""
  }

  func borrowedView(_ view: String) -> String {
    self == .lifetime ? "_overrideLifetime(\(view), borrowing: self)" : view
  }
}

/// Describes one property in generated partial storage.
public struct StreamParseableField: Sendable {
  public var name: TokenSyntax
  public var type: TypeSyntax
  /// Byte-exact keys used as written, or `nil` to convert `name` via `keyDecodingStrategy`
  /// (wildcard `_` enum payloads default to positional `_<index>` keys without conversion).
  public var explicitKeys: [String]?
  public var initialCapacity: ExprSyntax?
  /// Type conforming to `StreamCompletedValueConversion`.
  public var completedConversion: TypeSyntax?
  /// Storage for `String`/`Swift.String` leaves in `type` (matched syntactically, ignoring aliases).
  /// Mutually exclusive with `completedConversion` in validated plans.
  public var partialStrings: StreamPartialStrings
  /// Fallback used by `init(orInitial:)` for a nonoptional field with `completedConversion`.
  public var defaultValue: ExprSyntax?

  public init(
    name: TokenSyntax,
    type: some TypeSyntaxProtocol,
    explicitKeys: [String]? = nil,
    initialCapacity: (any ExprSyntaxProtocol)? = nil,
    completedConversion: (any TypeSyntaxProtocol)? = nil,
    partialStrings: StreamPartialStrings = .streamString,
    defaultValue: (any ExprSyntaxProtocol)? = nil
  ) {
    self.name = name
    self.type = TypeSyntax(type)
    self.explicitKeys = explicitKeys
    self.initialCapacity = initialCapacity.map { ExprSyntax($0) }
    self.completedConversion = completedConversion.map { TypeSyntax($0) }
    self.partialStrings = partialStrings
    self.defaultValue = defaultValue.map { ExprSyntax($0) }
  }
}

/// Stored field metadata emitted in a generated object `Partial`.
public struct StreamPartialFieldDescriptor: Sendable {
  public let memberName: TokenSyntax
  public let unescapedName: String
  public let storageType: TypeSyntax
  /// Keys routing to this member in supplied order; emit the first.
  public let keys: [StreamDecodedKey]

  public init(
    memberName: TokenSyntax,
    unescapedName: String,
    storageType: TypeSyntax,
    keys: [StreamDecodedKey]
  ) {
    self.memberName = memberName
    self.unescapedName = unescapedName
    self.storageType = storageType
    self.keys = keys
  }
}

/// Additive attributes, conformances, and members appended to a generated `Partial` struct.
/// Callers must avoid colliding with generated member names and conformances.
public struct StreamPartialCustomization {
  public var attributes: AttributeListSyntax
  public var conformances: [TypeSyntax]
  public var members: MemberBlockItemListSyntax

  public init(
    attributes: AttributeListSyntax = AttributeListSyntax([]),
    conformances: [TypeSyntax] = [],
    members: MemberBlockItemListSyntax = MemberBlockItemListSyntax([])
  ) {
    self.attributes = attributes
    self.conformances = conformances
    self.members = members
  }

  var isEmpty: Bool {
    self.attributes.isEmpty && self.conformances.isEmpty && self.members.isEmpty
  }
}

/// Validation errors for object and enum generation plans.
@nonexhaustive
public enum StreamObjectGenerationError: Error, Equatable, Sendable, CustomStringConvertible {
  case incompatibleInliningAccess
  case emptyFieldName
  case invalidFieldName(String)
  case duplicateField(String)
  case duplicateKey(String)
  case initialCapacityWithCompletedConversion(field: String)
  case missingCompletedConversionDefault(field: String)
  case partialStringsWithCompletedConversion(field: String)
  case hooksRequireObjectRepresentation

  public var description: String {
    switch self {
    case .incompatibleInliningAccess:
      "Explicit inlining requires public or package access."
    case .emptyFieldName: "A stream field name must not be empty."
    case .invalidFieldName(let name): "The stream field name '\(name)' is not a Swift identifier."
    case .duplicateField(let name): "The stream field '\(name)' occurs more than once."
    case .duplicateKey(let key): "The stream key '\(key)' occurs more than once."
    case .initialCapacityWithCompletedConversion(let field):
      "The stream field '\(field)' cannot combine initialCapacity with completedConversion."
    case .missingCompletedConversionDefault(let field):
      "The nonoptional converted stream field '\(field)' requires a defaultValue for init(orInitial:)."
    case .partialStringsWithCompletedConversion(let field):
      "The stream field '\(field)' cannot combine String storage with completedConversion."
    case .hooksRequireObjectRepresentation:
      "Partial members and recognition hooks require the case-keyed object enum representation."
    }
  }
}

/// Reusable plan for generating object `Partial`, `View`, and conversion syntax.
/// Generated code expects the host file to `import StreamParsing`.
public struct StreamObjectGeneration: Sendable {
  public let fields: [StreamParseableField]
  // Parallel to `fields`.
  private let keys: [[StreamDecodedKey]]
  /// Emitted `Partial` field descriptors in `fields` order, reflecting syntactic lowering without resolving aliases.
  public var partialFields: [StreamPartialFieldDescriptor] {
    zip(self.fields, self.keys).map { field, keys in
      StreamPartialFieldDescriptor(
        memberName: .identifier(Self.memberName(field.name)),
        unescapedName: Self.bareName(field.name),
        storageType: TypeSyntax("\(raw: self.memberType(field))"),
        keys: keys
      )
    }
  }

  public let partialMembers: StreamPartialMembers
  public let configuration: StreamGenerationConfiguration
  private var schemaPlan: SchemaPlan
  // Recovery plans skip `conversionsSyntax` validation.
  let isValidated: Bool

  /// Creates and validates an object generation plan, throwing `StreamObjectGenerationError` on invalid input.
  public init(
    fields: some Sequence<StreamParseableField>,
    partialMembers: StreamPartialMembers = .optional,
    configuration: StreamGenerationConfiguration = StreamGenerationConfiguration()
  ) throws {
    let fields = Array(fields)
    if configuration.inlining == .always,
      configuration.accessLevel != .public, configuration.accessLevel != .package
    {
      throw StreamObjectGenerationError.incompatibleInliningAccess
    }
    var names = Set<String>()
    var keys = Set<[UInt8]>()
    for field in fields {
      let name = Self.bareName(field.name)
      guard !name.isEmpty else { throw StreamObjectGenerationError.emptyFieldName }
      guard Self.isValidMemberName(field.name) else {
        throw StreamObjectGenerationError.invalidFieldName(name)
      }
      guard names.insert(name).inserted else {
        throw StreamObjectGenerationError.duplicateField(name)
      }
      if field.completedConversion != nil, field.initialCapacity != nil {
        throw StreamObjectGenerationError.initialCapacityWithCompletedConversion(field: name)
      }
      if field.completedConversion != nil, field.partialStrings == .string {
        throw StreamObjectGenerationError.partialStringsWithCompletedConversion(field: name)
      }
      // Runtime-converted keys are checked when the schema table is built.
      for key in configuration.decodedKeys(for: field).compactMap(\.knownKey) {
        guard keys.insert(Array(key.utf8)).inserted else {
          throw StreamObjectGenerationError.duplicateKey(key)
        }
      }
    }
    self.init(
      fields: fields,
      partialMembers: partialMembers,
      configuration: configuration,
      isValidated: true
    )
  }

  /// Creates an unvalidated recovery plan for emitting expansion syntax after diagnosing source errors.
  public init(
    diagnosedFields fields: some Sequence<StreamParseableField>,
    partialMembers: StreamPartialMembers = .optional,
    configuration: StreamGenerationConfiguration = StreamGenerationConfiguration()
  ) {
    self.init(
      fields: Array(fields),
      partialMembers: partialMembers,
      configuration: configuration,
      isValidated: false
    )
  }

  private init(
    fields: [StreamParseableField],
    partialMembers: StreamPartialMembers,
    configuration: StreamGenerationConfiguration,
    isValidated: Bool
  ) {
    self.fields = fields
    self.keys = fields.map(configuration.decodedKeys(for:))
    self.partialMembers = partialMembers
    self.configuration = configuration
    self.isValidated = isValidated
    self.schemaPlan = SchemaPlan()
    self.schemaPlan = self.buildPlan()
  }

  // Non-nil when any key converts at runtime, bypassing the generated word switch.
  private var keyDecodingAtSchemaBuild: ExprSyntax? {
    self.keys.joined().contains { $0.knownKey == nil } ? self.configuration.keyDecodingStrategy : nil
  }

  private func storageMembers() -> MemberBlockItemListSyntax {
    self.members(
      self.fields
        .map {
          "\(self.access)var \(Self.memberName($0.name)): \(self.memberType($0))"
        }
        .joined(separator: "\n")
    )
  }

  private func initializer() -> InitializerDeclSyntax {
    let parameters = self.fields
      .map {
        "\(Self.memberName($0.name)): \(self.memberType($0)) = \((self.partialMembers == .optional ? "nil" : ".streamInitialValue()"))"
      }
      .joined(separator: ",\n  ")
    let assignments = self.fields
      .map {
        "  self.\(Self.memberName($0.name)) = \(Self.memberName($0.name))"
      }
      .joined(separator: "\n")
    return self.declaration(
      """
      \(self.access)init(
        \(parameters)
      ) {
      \(assignments)
      }
      """,
      as: InitializerDeclSyntax.self
    )
  }

  private func initialValueMembers() -> MemberBlockItemListSyntax {
    if self.isGeneric {
      // Generic contexts disallow stored statics and avoid generic value-witness template copies.
      return self.members(
        """
        \(self.inline)\(self.access)static func streamInitialValue() -> Self {
          Self()
        }

        \(self.inline)\(self.access)static var _streamOpensByConstruction: Bool { true }
        """
      )
    }
    let templateAccess = self.inlinable ? "@usableFromInline " : "private "
    return self.members(
      """
      \(templateAccess)static let _streamInitialValueTemplate: Self = Self()

      \(self.inline)\(self.access)static func streamInitialValue() -> Self {
        Self._streamInitialValueTemplate
      }
      """
    )
  }

  private func observationMembers() -> MemberBlockItemListSyntax {
    let paths = self.fields.map { "\\.\(Self.memberName($0.name))" }.joined(separator: ", ")
    return self.members(
      """
      #if !hasFeature(Embedded)
      \(self.access)static var streamObservationFields: [PartialKeyPath<Self>] {
        [\(paths)]
      }
      #endif
      """
    )
  }

  private func viewDeclaration(
    additionalMembers: MemberBlockItemListSyntax = MemberBlockItemListSyntax([])
  ) -> StructDeclSyntax {
    let viewName = self.configuration.names.viewType.trimmedDescription
    let partialName = self.configuration.names.partialType.trimmedDescription
    let accessors = self.fields
      .map { field -> String in
        let fieldName = Self.memberName(field.name)
        let type = self.partialType(field)
        let mode = self.configuration.viewMode
        return """
            \(self.inline)\(self.access)var \(fieldName): \(type).View? {
              \(mode.lifetimeAttribute(borrowing: "self", indentation: "    "))get {
                guard let address = StreamParsingCore._streamMemberAddress(&self._streamStorage.pointee.\(fieldName)) else {
                  return nil
                }
                return \(mode.borrowedView("\(type).streamView(address)"))
              }
            }
          """
      }
      .joined(separator: "\n\n")
    let frozen = self.inlinable ? "@frozen " : ""
    let mode = self.configuration.viewMode
    var declaration = self.declaration(
      """
      \(mode.unsafeAttribute)\(frozen)\(self.access)struct \(viewName): \(mode.viewConstraints) {
        \(self.access)let _streamStorage: UnsafeMutablePointer<\(partialName)>

        \(mode.lifetimeAttribute(borrowing: "storage", indentation: "  "))\(self.inline)\(self.access)init(_ storage: UnsafeMutableRawPointer) {
          self._streamStorage = storage.assumingMemoryBound(to: \(partialName).self)
        }

      \(accessors)
      }
      """,
      as: StructDeclSyntax.self
    )
    guard !additionalMembers.isEmpty else { return declaration }
    var members = self.terminated(declaration.memberBlock.members, nextIndentation: .spaces(2))
    members.append(contentsOf: additionalMembers.indented(by: .spaces(2)))
    declaration.memberBlock.members = members
    return declaration
  }

  private func streamViewFunction() -> FunctionDeclSyntax {
    let viewName = self.configuration.names.viewType.trimmedDescription
    let mode = self.configuration.viewMode
    let lifetime = mode == .lifetime ? mode.lifetimeAttribute(borrowing: "storage") : "@unsafe\n"
    return self.declaration(
      """
      \(lifetime)\(self.inline)\(self.access)static func streamView(_ storage: UnsafeMutableRawPointer) -> \(viewName) {
        \(viewName)(storage)
      }
      """,
      as: FunctionDeclSyntax.self
    )
  }

  private func fieldIdentifierDeclaration() -> EnumDeclSyntax {
    let constants = self.fields.enumerated()
      .map { index, field in
        // Generic contexts disallow `static let`.
        self.inlinable || self.isGeneric
          ? "  \(self.inline)static var \(Self.memberName(field.name)): Int32 { \(index) }"
          : "  static let \(Self.memberName(field.name)): Int32 = \(index)"
      }
      .joined(separator: "\n")
    let access = self.inlinable ? "@usableFromInline " : "private "
    return self.declaration("\(access)enum StreamField {\n\(constants)\n}", as: EnumDeclSyntax.self)
  }

  private func matchFieldFunction() -> FunctionDeclSyntax {
    let cases = self.schemaPlan.matches.joined(separator: "\n")
    let emptyField = zip(self.fields, self.keys).first { _, keys in
      keys.contains { $0.knownKey?.isEmpty == true }
    }
    let emptyGuard =
      emptyField.map { field, _ in
        "guard !key.isEmpty else { return Self.StreamField.\(Self.memberName(field.name)) }\n  "
      } ?? ""
    return self.declaration(
      """
      \(self.inline)\(self.access)static func streamMatchField(_ key: Span<UInt8>) -> Int32 {
        \(emptyGuard)switch key._streamPaddedLeadingWord() {
      \(cases)
        default: return -1
        }
      }
      """,
      as: FunctionDeclSyntax.self
    )
  }

  private func applyFunction(for operation: StreamApplyOperation) -> FunctionDeclSyntax {
    let (name, valueParameters) =
      switch operation {
      case .string:
        ("streamApplyString", ",\n  _ bytes: Span<UInt8>, _ info: StreamParsingCore.StringInfo")
      case .number:
        ("streamApplyNumber", ",\n  _ bytes: Span<UInt8>, _ info: StreamParsingCore.NumberInfo")
      case .boolean: ("streamApplyBoolean", ", _ value: Bool")
      case .null: ("streamApplyNull", "")
      }
    let cases = self.schemaPlan.apply[operation, default: []].joined(separator: "\n")
    let binding = cases.isEmpty ? "" : "  let p = storage.assumingMemoryBound(to: Self.self)\n"
    return self.declaration(
      """
      \(self.inline)\(self.access)static func \(name)(
        _ storage: UnsafeMutableRawPointer, _ field: Int32\(valueParameters)
      ) -> StreamParsingCore.StreamApplyResult {
      \(binding)  switch field {
      \(cases)
        default: return .unsupported
        }
      }
      """,
      as: FunctionDeclSyntax.self
    )
  }

  // Concrete `Partial` caches an entry in `static let` to skip type lookup; generic `Partial`
  // looks up by type inside an `@inlinable` getter.
  private func schemaProperty(recognitionHandler: TokenSyntax?) -> VariableDeclSyntax {
    if self.isGeneric {
      return self.declaration(
        """
        \(self.inline)\(self.access)static var streamSchema: StreamParsingCore.StreamSchema {
          \(self.schemaCache).schema(for: Self.self) {
        \(streamIndented(self.schemaBuild(recognitionHandler: recognitionHandler), by: 4))
          }
        }
        """,
        as: VariableDeclSyntax.self
      )
    }
    return self.declaration(
      """
      \(self.access)static var streamSchema: StreamParsingCore.StreamSchema { Self.streamSchemaEntry.schema }
      """,
      as: VariableDeclSyntax.self
    )
  }

  private func schemaBuild(recognitionHandler: TokenSyntax?) -> String {
    let recognition = recognitionHandler.map {
      "  onFieldRecognized: { storage, field in storage.assumingMemoryBound(to: Self.self).pointee.\($0.text)(field) },\n"
    } ?? ""
    var locals = self.schemaPlan.containerSchemas.map { $0 + "\n" }.joined()
    // Runtime-converted keys omit `matchField` so the schema derives its matcher from `fields`.
    var matcher = "  matchField: Self.streamMatchField,\n"
    if let strategy = self.keyDecodingAtSchemaBuild {
      let type = "StreamParsing.StreamKeyDecodingStrategy"
      locals += "let streamKeyDecodingStrategy = (\(strategy.trimmedDescription) as \(type))\n"
      matcher = ""
    }
    let entries = self.schemaPlan.fields.joined(separator: "\n")
    return """
      \(locals)let streamFields = StreamParsingCore._streamFields(of: Self.self, prototype: Self()) { p in
        [
      \(entries)
        ]
      }
      return StreamParsingCore.StreamSchema(
        shape: .object,
      \(matcher)\(recognition)  applyString: Self.streamApplyString,
        applyNumber: Self.streamApplyNumber,
        applyBoolean: Self.streamApplyBoolean,
        applyNull: Self.streamApplyNull,
        fields: streamFields
      )
      """
  }

  // Coerced so leading-dot members resolve inside `Partial`.
  private var schemaCache: String {
    self.configuration.schemaCache.map {
      "(\($0.trimmedDescription) as StreamParsingCore.StreamSchemaCache)"
    } ?? "StreamParsingCore.StreamSchemaCache.shared"
  }

  private func schemaEntryProperty(recognitionHandler: TokenSyntax?) -> VariableDeclSyntax {
    self.declaration(
      """
      private static let streamSchemaEntry = \(self.schemaCache).entry(for: Self.self) {
      \(streamIndented(self.schemaBuild(recognitionHandler: recognitionHandler), by: 2))
      }
      """,
      as: VariableDeclSyntax.self
    )
  }

  private func schemaMembers(recognitionHandler: TokenSyntax?) -> MemberBlockItemListSyntax {
    var result = MemberBlockItemListSyntax([])
    if !self.fields.isEmpty {
      result.append(self.member(self.fieldIdentifierDeclaration()))
    }
    if self.keyDecodingAtSchemaBuild == nil {
      result.append(self.member(self.matchFieldFunction()))
    }
    for operation in [StreamApplyOperation.string, .number, .boolean, .null] {
      result.append(self.member(self.applyFunction(for: operation)))
    }
    if !self.isGeneric {
      result.append(self.member(self.schemaEntryProperty(recognitionHandler: recognitionHandler)))
    }
    result.append(self.member(self.schemaProperty(recognitionHandler: recognitionHandler)))
    return result
  }

  /// Field names paired with their `StreamFieldID` expressions in declaration order; aliases share their field's ID.
  public var fieldIdentifiers: [(name: TokenSyntax, identifier: ExprSyntax)] {
    self.fields.enumerated().map { index, field in
      (name: field.name, identifier: ExprSyntax("StreamParsingCore._streamFieldID(\(raw: index))"))
    }
  }

  /// Generates the `Partial` struct with optional customizations and a field-recognition hook.
  /// Additional stored members must have defaults and be `Sendable`; `onFieldRecognized` runs
  /// before applying each recognized key (receiving `self` and the `StreamFieldID` from `fieldIdentifiers`).
  public func structDeclarationSyntax(
    in context: some MacroExpansionContext,
    partialCustomization: StreamPartialCustomization = StreamPartialCustomization(),
    @MemberBlockItemListBuilder additionalMembers:
      () throws -> MemberBlockItemListSyntax = { [] },
    @MemberBlockItemListBuilder additionalViewMembers:
      () throws -> MemberBlockItemListSyntax = { [] },
    @CodeBlockItemListBuilder onFieldRecognized:
      (ExprSyntax, ExprSyntax) throws -> CodeBlockItemListSyntax = { _, _ in [] }
  ) rethrows -> StructDeclSyntax {
    let format = BasicFormat(indentationWidth: .spaces(2))
    let additions = try additionalMembers().formatted(using: format).cast(MemberBlockItemListSyntax.self)
    let customizedMembers = partialCustomization.members.formatted(using: format)
      .cast(MemberBlockItemListSyntax.self)
    let viewAdditions = try additionalViewMembers().formatted(using: format).cast(MemberBlockItemListSyntax.self)
    let fieldParameter = context.makeUniqueName("streamRecognizedField")
    let body = try onFieldRecognized(
      ExprSyntax("self"), ExprSyntax(DeclReferenceExprSyntax(baseName: fieldParameter))
    )
    var handler: FunctionDeclSyntax?
    if !body.isEmpty {
      let name = context.makeUniqueName("streamDidRecognizeField")
      var declaration = self.declaration(
        "private mutating func \(name.text)(_ \(fieldParameter.text): StreamParsingCore.StreamFieldID) {}",
        as: FunctionDeclSyntax.self
      )
      declaration.body = CodeBlockSyntax(statements: body)
      handler = declaration.formatted(using: format).cast(FunctionDeclSyntax.self)
    }
    let partialName = self.configuration.names.partialType.trimmedDescription
    let view = self.viewDeclaration(additionalMembers: viewAdditions)
    var members = self.storageMembers()
    members.append(self.member(self.initializer()))
    members.append(contentsOf: self.initialValueMembers())
    members.append(contentsOf: self.observationMembers())
    members.append(self.member(view))
    let configuredViewName = self.configuration.names.viewType.trimmedDescription
    if configuredViewName != TokenSyntax.streamView.text {
      members.append(
        contentsOf: self.members("\(self.access)typealias View = \(configuredViewName)")
      )
    }
    members.append(self.member(self.streamViewFunction()))
    members.append(contentsOf: self.schemaMembers(recognitionHandler: handler?.name))
    if let handler {
      members.append(self.member(handler))
    }
    members.append(contentsOf: self.terminated(additions))
    members.append(contentsOf: self.terminated(customizedMembers))
    if let lastIndex = members.indices.last {
      members[lastIndex].trailingTrivia = .newline
    }
    // Omitted on generic `Partial`: macros cannot emit conditional `Sendable` extensions on nested
    // types.
    let sendable = self.isGeneric ? "" : ", Sendable"
    var declaration = self.declaration(
      """
      \(self.access)struct \(partialName): \(TypeSyntax.streamParseable),
        \(TypeSyntax.streamParseableObject)\(sendable) {
        \(self.access)typealias Partial = Self
      }
      """,
      as: StructDeclSyntax.self
    )
    var declarationMembers = self.terminated(
      declaration.memberBlock.members,
      nextIndentation: .spaces(2)
    )
    declarationMembers.append(contentsOf: members.indented(by: .spaces(2)))
    declaration.memberBlock.members = declarationMembers
    for var attribute in partialCustomization.attributes {
      if !attribute.trailingTrivia.description.contains("\n") {
        attribute.trailingTrivia += .newline
      }
      declaration.attributes.append(attribute)
    }
    if !partialCustomization.conformances.isEmpty {
      var inheritedTypes = declaration.inheritanceClause!.inheritedTypes
      let lastIndex = inheritedTypes.index(before: inheritedTypes.endIndex)
      inheritedTypes[lastIndex].type = inheritedTypes[lastIndex].type.trimmed
      inheritedTypes[lastIndex].trailingComma = .commaToken(trailingTrivia: .space)
      for (index, type) in partialCustomization.conformances.enumerated() {
        let isLast = index == partialCustomization.conformances.count - 1
        inheritedTypes.append(InheritedTypeSyntax(
          type: type.trimmed,
          trailingComma: isLast ? nil : .commaToken(trailingTrivia: .space),
          trailingTrivia: isLast ? .space : nil
        ))
      }
      declaration.inheritanceClause!.inheritedTypes = inheritedTypes
    }
    return declaration
  }

}

extension StreamObjectGeneration {
  private struct SchemaPlan: Sendable {
    var matches = [String]()
    var fields = [String]()
    var containerSchemas = [String]()
    var apply = [StreamApplyOperation: [String]]()
  }

  enum FieldShape {
    case scalarOrObject
    case array(TypeSyntax)
    case dictionary(TypeSyntax)
  }

  var access: String { self.configuration.accessPrefix }
  var inlinable: Bool { self.configuration.isInlinable(self.configuration.inlining) }
  var inline: String { self.configuration.inlinableAttribute() }
  var isGeneric: Bool { !self.configuration.genericParameters.isEmpty }

  func mentionsGenericParameter(_ type: some SyntaxProtocol) -> Bool {
    guard self.isGeneric else { return false }
    let names = Set(self.configuration.genericParameters.map(\.text))
    return type.tokens(viewMode: .sourceAccurate).contains { token in
      guard case .identifier(let text) = token.tokenKind, names.contains(text) else { return false }
      return token.parent?.is(IdentifierTypeSyntax.self) ?? false
    }
  }

  // Delegated at build time (`_streamDelegatedFieldRoute`): converted members use
  // `ConvertedPartial`'s schema, and generic-parameter fields can't resolve via syntax overloads.
  func isDelegated(_ field: StreamParseableField) -> Bool {
    if field.completedConversion != nil { return true }
    guard case .scalarOrObject = self.fieldShape(field.type) else { return false }
    return self.mentionsGenericParameter(field.type)
  }

  private func buildPlan() -> SchemaPlan {
    var result = SchemaPlan()
    for (field, keys) in zip(self.fields, self.keys) {
      let member = Self.memberName(field.name)
      let fieldID = "Self.StreamField.\(member)"
      for key in keys.compactMap(\.knownKey) {
        let label = streamWordCaseLabel(key, input: "key", byteCount: ExprSyntax("key.count"))
        result.matches.append("  \(label): return \(fieldID)")
      }
      let target = "p.pointee.\(member)"
      let schema = self.schemaName(field)
      let capacity =
        field.initialCapacity.map { ", initialCapacity: \($0.trimmedDescription)" } ?? ""
      let delegated = self.isDelegated(field)
      // Delegated routes carry capacity hints on `StreamField` instead of `_streamFieldRoute`.
      let route =
        delegated
        ? "StreamParsingCore._streamDelegatedFieldRoute(&\(target))"
        : "_streamFieldRoute(&\(target), schema: \(schema)\(capacity))"
      let entryCapacity =
        delegated ? field.initialCapacity.map { ", capacity: \($0.trimmedDescription)" } ?? "" : ""
      for key in keys {
        // Runtime-converted keys reuse the schema build's local strategy.
        let keyExpression =
          key.convertedName.map {
            "streamKeyDecodingStrategy.key(for: \(StringLiteralExprSyntax(content: $0).trimmedDescription))"
          } ?? key.expression.trimmedDescription
        result.fields.append(
          """
              StreamParsingCore.StreamField(
                key: \(keyExpression), index: \(fieldID),
                route: \(route),
                offset: StreamParsingCore._streamFieldOffset(&\(target), in: p)\(entryCapacity)
              ),
          """
        )
      }
      if delegated {
        // Generic parameters cannot resolve through `_streamApplyNull` overloads.
        result.apply[.null, default: []]
          .append("  case \(fieldID): return StreamParsingCore._streamDelegatedApplyNull(&\(target))")
        continue
      }
      let (isContainer, expression) = self.containerSchema(for: field)
      result.containerSchemas.append("let \(schema) = \(expression)")
      for operation in [StreamApplyOperation.string, .number, .boolean, .null]
      where !isContainer || operation == .null {
        let expression =
          switch operation {
          case .string: "_streamApply(&\(target), utf8: bytes, info: info\(capacity))"
          case .number: "_streamApply(&\(target), bytes: bytes, info: info)"
          case .boolean: "_streamApply(&\(target), boolean: value)"
          case .null: "StreamParsing._streamApplyNull(&\(target))"
          }
        result.apply[operation, default: []].append("  case \(fieldID): return \(expression)")
      }
    }
    return result
  }

  private func schemaName(_ field: StreamParseableField) -> String {
    Self.memberName(
      TokenSyntax.identifier("streamObjectMemberSchema_\(Self.bareName(field.name))")
    )
  }

  private func containerSchema(for field: StreamParseableField) -> (isContainer: Bool, expression: String) {
    switch self.fieldShape(field.type) {
    case .scalarOrObject:
      (false, "_streamObjectMemberSchema(for: (\(self.partialType(field))).self)")
    case .array, .dictionary:
      (true, self.schemaExpression(field.type, strings: field.partialStrings))
    }
  }

  private func partialType(_ field: StreamParseableField) -> String {
    if let conversion = field.completedConversion {
      return Self.convertedPartialType(conversion)
    }
    if Self.storesStrings(field) {
      return Self.stringStoragePartialType(field.type.streamUnwrappedOptionalType)
    }
    if case .dictionary(let value) = self.fieldShape(field.type) {
      return "StreamParsingCore.StreamDictionary<\(value.trimmedDescription).Partial>"
    }
    return "\(field.type.streamUnwrappedOptionalType.trimmedDescription).Partial"
  }

  static func convertedPartialType(_ conversion: TypeSyntax) -> String {
    "StreamParsingCore.ConvertedPartial<\(conversion.trimmedDescription)>"
  }

  private func memberType(_ field: StreamParseableField) -> String {
    let base = self.partialType(field)
    return (self.partialMembers == .optional) || field.type.streamIsOptional
      ? "\(base)?" : base
  }

  func fieldShape(_ type: TypeSyntax) -> FieldShape {
    Self.fieldShape(type)
  }

  static func fieldShape(_ type: TypeSyntax) -> FieldShape {
    let type = type.streamUnwrappedOptionalType
    if let array = type.as(ArrayTypeSyntax.self) { return .array(array.element) }
    if let dictionary = type.as(DictionaryTypeSyntax.self) { return .dictionary(dictionary.value) }
    if let arguments = streamGenericArguments(type), arguments.count == 1,
      streamTypeName(type) == "Array",
      case .type(let element) = arguments.first!.argument
    {
      return .array(element)
    }
    if let arguments = streamGenericArguments(type), arguments.count == 2,
      streamTypeName(type) == "Dictionary",
      case .type(let value) = arguments[arguments.index(after: arguments.startIndex)].argument
    {
      return .dictionary(value)
    }
    return .scalarOrObject
  }

  private func schemaExpression(_ type: TypeSyntax, strings: StreamPartialStrings) -> String {
    switch self.fieldShape(type) {
    case .array(let element):
      self.containerSchemaExpression("Array", element: element, label: "element", strings: strings)
    case .dictionary(let value):
      self.containerSchemaExpression("Dictionary", element: value, label: "value", strings: strings)
    case .scalarOrObject:
      // Generic parameters only conform to `StreamPartial`, so read `streamSchema` directly.
      self.mentionsGenericParameter(type)
        ? "\(type.streamUnwrappedOptionalType.trimmedDescription).Partial.streamSchema"
        : "_streamSchema(for: \(Self.partialSpelling(type.streamUnwrappedOptionalType, strings: strings)).self)"
    }
  }

  private func containerSchemaExpression(
    _ kind: String,
    element: TypeSyntax,
    label: String,
    strings: StreamPartialStrings
  ) -> String {
    let storage = Self.partialSpelling(element.streamUnwrappedOptionalType, strings: strings)
    let builder =
      element.streamIsOptional ? "_streamOptional\(kind)Schema" : "_stream\(kind)Schema"
    let schema = self.schemaExpression(element, strings: strings)
    return "\(builder)(\(storage).self, \(label): \(schema))"
  }

  // MARK: - String storage

  // Syntactic match only; macros cannot see through type aliases.
  static func isStringLeaf(_ type: TypeSyntax) -> Bool {
    if let identifier = type.as(IdentifierTypeSyntax.self) {
      return identifier.name.text == "String" && identifier.genericArgumentClause == nil
    }
    if let member = type.as(MemberTypeSyntax.self) {
      return member.name.text == "String" && member.genericArgumentClause == nil
        && member.baseType.trimmedDescription == "Swift"
    }
    return false
  }

  // True if `type` reaches a `String` leaf through optionals/arrays/dictionaries (keys excluded).
  package static func containsStringLeaf(_ type: TypeSyntax) -> Bool {
    if type.streamIsOptional { return Self.containsStringLeaf(type.streamUnwrappedOptionalType) }
    switch Self.fieldShape(type) {
    case .array(let element): return Self.containsStringLeaf(element)
    case .dictionary(let value): return Self.containsStringLeaf(value)
    case .scalarOrObject: return Self.isStringLeaf(type)
    }
  }

  // Types without `String` leaves keep the standard expansion.
  static func storesStrings(_ field: StreamParseableField) -> Bool {
    field.completedConversion == nil && field.partialStrings == .string
      && Self.containsStringLeaf(field.type)
  }

  static func partialSpelling(_ type: TypeSyntax, strings: StreamPartialStrings) -> String {
    strings == .string && Self.containsStringLeaf(type)
      ? Self.stringStoragePartialType(type) : "\(type.trimmedDescription).Partial"
  }

  // `T.Partial` with `String` leaves kept as `String`.
  static func stringStoragePartialType(_ type: TypeSyntax) -> String {
    if type.streamIsOptional {
      return "\(Self.stringStoragePartialType(type.streamUnwrappedOptionalType))?"
    }
    switch Self.fieldShape(type) {
    case .array(let element):
      return "StreamParsingCore.StreamArray<\(Self.stringStoragePartialType(element))>"
    case .dictionary(let value):
      return "StreamParsingCore.StreamDictionary<\(Self.stringStoragePartialType(value))>"
    case .scalarOrObject:
      return Self.isStringLeaf(type) ? "String" : "\(type.trimmedDescription).Partial"
    }
  }

  package static func bareName(_ token: TokenSyntax) -> String {
    let text = token.text
    return text.count > 2 && text.hasPrefix("`") && text.hasSuffix("`")
      ? String(text.dropFirst().dropLast()) : text
  }

  static func memberName(_ token: TokenSyntax) -> String {
    let text = token.trimmedDescription
    if text.hasPrefix("`") && text.hasSuffix("`") { return text }
    return Self.isMemberIdentifier(text) ? text : "`\(text)`"
  }

  private static func isValidMemberName(_ token: TokenSyntax) -> Bool {
    Self.isMemberIdentifier(Self.memberName(token))
  }

  private static func isMemberIdentifier(_ text: String) -> Bool {
    guard let declaration = try? VariableDeclSyntax("var \(raw: text): Int") else { return false }
    return !Syntax(declaration).hasError
  }

  func members(_ source: String) -> MemberBlockItemListSyntax {
    self.terminated(streamParsedMembers(source))
  }

  private func terminated(
    _ members: MemberBlockItemListSyntax,
    nextIndentation: Trivia = []
  ) -> MemberBlockItemListSyntax {
    guard let lastIndex = members.indices.last else { return members }
    var result = members
    result[lastIndex].trailingTrivia = .newlines(2) + nextIndentation
    return result
  }

  private func member(_ declaration: some DeclSyntaxProtocol) -> MemberBlockItemSyntax {
    var declaration = DeclSyntax(declaration)
    declaration.trailingTrivia = .newlines(2)
    return MemberBlockItemSyntax(decl: declaration)
  }

  func declaration<T: DeclSyntaxProtocol>(_ source: String, as type: T.Type) -> T {
    let declaration = DeclSyntax("\(raw: source)")
    return declaration.as(T.self)!
  }
}
