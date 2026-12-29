// Shared by `@StreamParseable` (macro expansion) and `StreamKeyDecodingStrategy` (runtime schema
// build) so both always agree on built-in key conversions.
public enum StreamDefaultKeyConversion: Hashable, Sendable {
  case snakeCase
  case screamingSnakeCase
  case kebabCase
  case pascalCase

  public func key(for name: String) -> String {
    switch self {
    case .snakeCase: Self.joinedWords(of: name, separator: "_", uppercased: false)
    case .screamingSnakeCase: Self.joinedWords(of: name, separator: "_", uppercased: true)
    case .kebabCase: Self.joinedWords(of: name, separator: "-", uppercased: false)
    case .pascalCase: Self.capitalized(name)
    }
  }

  private static func capitalized(_ name: String) -> String {
    guard let first = name.firstIndex(where: { $0 != "_" }) else { return name }
    return String(name[..<first]) + name[first].uppercased() + name[name.index(after: first)...]
  }

  private static func joinedWords(
    of name: String,
    separator: Character,
    uppercased: Bool
  ) -> String {
    let characters = Array(name)
    // Leading and trailing underscores are kept as declared, and are not separators.
    guard let start = characters.firstIndex(where: { $0 != "_" }),
      let last = characters.lastIndex(where: { $0 != "_" })
    else { return name }
    var key = String(characters[..<start])
    for index in start...last {
      let character = characters[index]
      // Each underscore in the name is a separator, so `a__b` keeps both.
      if character == "_" {
        key.append(separator)
        continue
      }
      // `aB` starts a word at `B`; `ABc` starts one at `B`, closing the acronym before it.
      if index > start, character.isUppercase {
        let previous = characters[index - 1]
        if previous != "_",
          !previous.isUppercase || (index < last && characters[index + 1].isLowercase)
        {
          key.append(separator)
        }
      }
      key += uppercased ? character.uppercased() : character.lowercased()
    }
    return key + String(characters[(last + 1)...])
  }
}
