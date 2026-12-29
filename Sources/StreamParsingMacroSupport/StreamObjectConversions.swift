import SwiftSyntax
import SwiftSyntaxBuilder

/// A stored property of the whole type that is absent from the partial and has no initializer.
///
/// Every generated conversion initializer assigns it `value`. A property that declares its own
/// initializer is already set and must not be listed; for a `let`, a second assignment does not
/// compile.
public struct StreamUnparsedMember: Sendable {
  /// The Swift member identifier, including backticks when already escaped.
  public var name: TokenSyntax
  /// The expression assigned by the conversion initializers.
  public var value: ExprSyntax

  /// Creates an unparsed member assigned `value`, which is `nil` by default.
  public init(name: TokenSyntax, value: some ExprSyntaxProtocol = NilLiteralExprSyntax()) {
    self.name = name
    self.value = ExprSyntax(value)
  }
}

extension StreamObjectGeneration {
  /// Generates the members that make the whole type `StreamParseable` against this plan's
  /// partial: `streamPartialValue`, `init?(streamPartial:)`, and `init(orInitial:)`.
  ///
  /// Place the result in an extension of the whole type rather than its body: initializers
  /// declared in the body suppress the memberwise initializer. Each field's `name` must name a
  /// stored property of the whole type whose type is the field's `type`.
  ///
  /// A configured partial type name other than `Partial` also emits `typealias Partial`.
  ///
  /// `init(orInitial:)` falls back to each member's stream initial value, recursively. A
  /// converted member has no such value, so a nonoptional one falls back to its `defaultValue`.
  ///
  /// - Parameters:
  ///   - unparsedMembers: Stored properties absent from the partial that have no initializer.
  ///   - partialValueInlining: Inlining for `streamPartialValue`, the only generated member that
  ///     reads the whole type's stored properties. `nil` uses `configuration.inlining`. The plan
  ///     doesn't check that those properties are readable from an inlinable context; a host
  ///     whose properties are less visible than the type passes `.never`.
  /// - Throws: `StreamObjectGenerationError.missingCompletedConversionDefault` for a nonoptional
  ///   converted field without a `defaultValue`, and `.duplicateField` for an unparsed member
  ///   that repeats a name. A plan created with `diagnosedFields:` skips these checks and emits
  ///   recovery syntax instead.
  public func conversionsSyntax(
    unparsedMembers: [StreamUnparsedMember] = [],
    partialValueInlining: StreamInliningMode? = nil
  ) throws -> MemberBlockItemListSyntax {
    if self.isValidated {
      try self.validateConversions(unparsedMembers: unparsedMembers)
    }
    let partialName = self.configuration.names.partialType.trimmedDescription
    let typealiasDeclaration =
      partialName == TokenSyntax.streamPartial.text
      ? "" : "\(self.access)typealias Partial = \(partialName)\n\n"
    var members = self.members(
      typealiasDeclaration
        + self.streamPartialValueSource(inlining: partialValueInlining)
        + "\n\n"
        + self.initializersSource(unparsedMembers: unparsedMembers)
    )
    // Strip trailing trivia so callers control spacing around emitted members.
    members[members.index(before: members.endIndex)].trailingTrivia = []
    return members
  }

  func validateConversions(unparsedMembers: [StreamUnparsedMember]) throws {
    for field in self.fields
    where field.completedConversion != nil && !field.type.streamIsOptional
      && field.defaultValue == nil
    {
      throw StreamObjectGenerationError.missingCompletedConversionDefault(
        field: Self.bareName(field.name)
      )
    }
    // Repeated names would compile and silently overwrite parsed values.
    var names = Set(self.fields.map { Self.bareName($0.name) })
    for member in unparsedMembers {
      let name = Self.bareName(member.name)
      guard names.insert(name).inserted else {
        throw StreamObjectGenerationError.duplicateField(name)
      }
    }
  }

  // MARK: - Whole to partial

  private func streamPartialValueSource(inlining: StreamInliningMode?) -> String {
    let arguments = self.fields
      .map {
        let name = Self.memberName($0.name)
        return "\(name): \(Self.partialValueExpression(for: $0, value: "self.\(name)"))"
      }
      .joined(separator: ",\n")
    return streamDeclarationSource(
      "\(self.configuration.inlinableAttribute(inlining))\(self.access)var streamPartialValue: Partial",
      body: arguments.isEmpty ? "Partial()" : "Partial(\n\(streamIndented(arguments, by: 2))\n)"
    )
  }

  static func partialValueExpression(for field: StreamParseableField, value member: String)
    -> String
  {
    let isOptional = field.type.streamIsOptional
    if let conversion = field.completedConversion {
      let wrapper = Self.convertedPartialType(conversion)
      return isOptional ? "\(member).map { \(wrapper)(value: $0) }" : "\(wrapper)(value: \(member))"
    }
    if Self.storesStrings(field) {
      return Self.stringStoredPartial(of: field.type, value: member)
    }
    // Keep `[K: V]` on `mapValues` (hash order) rather than `Dictionary.streamPartialValue`
    // (sorted) to preserve existing expansions.
    if field.type.streamUnwrappedOptionalType.is(DictionaryTypeSyntax.self) {
      let converted = "StreamParsingCore.StreamDictionary($0.mapValues(\\.streamPartialValue))"
      return isOptional
        ? "\(member).map { \(converted) }"
        : "StreamParsingCore.StreamDictionary(\(member).mapValues(\\.streamPartialValue))"
    }
    return "\(member).streamPartialValue"
  }

  // MARK: - String storage
  // `String` leaves are complete at every byte, so both directions just rewrap containers.

  static func stringStoredPartial(of type: TypeSyntax, value: String) -> String {
    if type.streamIsOptional {
      let wrapped = Self.stringStoredPartial(of: type.streamUnwrappedOptionalType, value: "$0")
      return wrapped == "$0" ? value : "\(value).map { \(wrapped) }"
    }
    switch Self.fieldShape(type) {
    case .array(let element):
      let converted = Self.stringStoredPartial(of: element, value: "$0")
      return converted == "$0"
        ? "StreamParsingCore.StreamArray(\(value))"
        : "StreamParsingCore.StreamArray(\(value).lazy.map { \(converted) })"
    case .dictionary(let element):
      let converted = Self.stringStoredPartial(of: element, value: "$0")
      return converted == "$0"
        ? "StreamParsingCore.StreamDictionary(\(value))"
        : "StreamParsingCore.StreamDictionary(\(value).mapValues { \(converted) })"
    case .scalarOrObject:
      return value
    }
  }

  static func stringStoredValue(of type: TypeSyntax, storage: String) -> String {
    if type.streamIsOptional {
      let wrapped = Self.stringStoredValue(of: type.streamUnwrappedOptionalType, storage: "$0")
      return wrapped == "$0" ? storage : "\(storage).map { \(wrapped) }"
    }
    switch Self.fieldShape(type) {
    case .array(let element):
      let converted = Self.stringStoredValue(of: element, storage: "$0")
      return converted == "$0" ? "Swift.Array(\(storage))" : "\(storage).map { \(converted) }"
    case .dictionary(let element):
      let converted = Self.stringStoredValue(of: element, storage: "$0")
      return converted == "$0"
        ? "Swift.Dictionary(\(storage))"
        : "Swift.Dictionary(\(storage)).mapValues { \(converted) }"
    case .scalarOrObject:
      return storage
    }
  }

  // Maps through the optional partial for required members so absence stays `nil`.
  private func stringStoredMemberValue(_ field: StreamParseableField) -> String {
    let storage = "partial.\(Self.memberName(field.name))"
    guard self.partialMembers == .optional, !field.type.streamIsOptional else {
      return Self.stringStoredValue(of: field.type, storage: storage)
    }
    let converted = Self.stringStoredValue(of: field.type, storage: "$0")
    return converted == "$0" ? storage : "\(storage).map { \(converted) }"
  }

  private static func stringStoredInitialValue(of type: TypeSyntax) -> String {
    if type.streamIsOptional { return "nil" }
    switch Self.fieldShape(type) {
    case .array: return "[]"
    case .dictionary: return "[:]"
    case .scalarOrObject: return "\"\""
    }
  }

  // MARK: - Partial to whole

  // `_streamValue`/`_streamValueOrInitial` bind member types from properties to type-check partial
  // spellings. Initializers cannot be `@inlinable` under library evolution.
  private func initializersSource(unparsedMembers: [StreamUnparsedMember]) -> String {
    let unparsedLines = unparsedMembers.map {
      "self.\(Self.memberName($0.name)) = \($0.value.trimmedDescription)"
    }

    // Prefixed locals avoid shadowing the `partial` parameter when a member is named `partial`.
    var strictLines = unparsedLines
    if !self.fields.isEmpty {
      let bindings = self.fields
        .map { field -> String in
          let name = Self.memberName(field.name)
          let local = Self.streamValueLocal(field.name)
          if Self.storesStrings(field) {
            let value = self.stringStoredMemberValue(field)
            return "  let \(local) = Self._streamStoredValue({ $0.\(name) }, \(value))"
          }
          guard field.completedConversion != nil else {
            return "  let \(local) = Self._streamValue({ $0.\(name) }, partial.\(name))"
          }
          let helper =
            field.type.streamIsOptional ? "_streamOptionalConvertedValue" : "_streamConvertedValue"
          return "  let \(local) = \(helper)(partial.\(name))"
        }
        .joined(separator: ",\n")
      strictLines = ["guard\n\(bindings)\nelse {\n  return nil\n}"]
        + self.fields.map {
          "self.\(Self.memberName($0.name)) = \(Self.streamValueLocal($0.name))"
        }
        + unparsedLines
    }

    let totalLines =
      self.fields.map { field -> String in
        let name = Self.memberName(field.name)
        if Self.storesStrings(field) {
          let value = self.stringStoredMemberValue(field)
          let initial = Self.stringStoredInitialValue(of: field.type)
          return "self.\(name) = Self._streamStoredValue({ $0.\(name) }, \(value), orInitial: \(initial))"
        }
        guard field.completedConversion != nil else {
          return "self.\(name) = Self._streamValueOrInitial({ $0.\(name) }, partial.\(name))"
        }
        let fallback =
          field.type.streamIsOptional ? "nil" : (field.defaultValue?.trimmedDescription ?? "nil")
        return "self.\(name) = _streamConvertedValue(partial.\(name)) ?? (\(fallback))"
      } + unparsedLines

    return [
      streamDeclarationSource(
        "\(self.access)init?(streamPartial partial: Partial)",
        body: strictLines.joined(separator: "\n")
      ),
      streamDeclarationSource(
        "\(self.access)init(orInitial partial: Partial)",
        body: totalLines.joined(separator: "\n")
      ),
    ]
    .joined(separator: "\n\n")
  }

  private static func streamValueLocal(_ name: TokenSyntax) -> String {
    Self.memberName(.identifier("streamValue_\(Self.bareName(name))"))
  }
}
