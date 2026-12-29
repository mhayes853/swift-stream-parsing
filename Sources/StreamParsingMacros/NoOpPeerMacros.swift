import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxMacros

// Marker attributes read by `@StreamParseable`; emit nothing of their own.
public protocol NoOpPeerMacro: PeerMacro {}

extension NoOpPeerMacro {
  public static func expansion(
    of node: AttributeSyntax,
    providingPeersOf declaration: some DeclSyntaxProtocol,
    in context: some MacroExpansionContext
  ) throws -> [DeclSyntax] {
    []
  }
}

// Diagnoses bare `@StreamParseableMember` since all parameters are optional.
public enum StreamParseableMemberMacro: PeerMacro {
  public static func expansion(
    of node: AttributeSyntax,
    providingPeersOf declaration: some DeclSyntaxProtocol,
    in context: some MacroExpansionContext
  ) throws -> [DeclSyntax] {
    // Explicit `nil` counts as unwritten, matching argument parsing.
    let arguments = node.arguments?.as(LabeledExprListSyntax.self) ?? []
    if arguments.allSatisfy({ $0.expression.is(NilLiteralExprSyntax.self) }) {
      context.diagnose(
        Diagnostic(
          node: node,
          message: MacroExpansionErrorMessage(
            """
            @StreamParseableMember needs an argument: key:, keyNames:, initialCapacity:, \
            partialStrings: or completedConversion:.
            """
          )
        )
      )
    }
    return []
  }
}

public enum StreamParseableIgnoredMacro: NoOpPeerMacro {}
public enum StreamParseableDefaultMacro: NoOpPeerMacro {}
