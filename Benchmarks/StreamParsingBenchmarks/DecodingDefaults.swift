import Foundation

// The stream parser models intentionally default absent members because an incomplete stream is
// valid input. Codable synthesis does not use those defaults when a key is absent, so the few
// heterogeneous real-world objects below get the same default-on-missing behavior explicitly.
private extension KeyedDecodingContainer {
  func decodeDefault<T: Decodable>(_ type: T.Type, forKey key: Key, default value: T) throws -> T {
    try decodeIfPresent(type, forKey: key) ?? value
  }
}

extension BenchmarkGSoCProject {
  private enum CodingKeys: String, CodingKey {
    case name, description, sponsor, author
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      name: try container.decodeDefault(String.self, forKey: .name, default: ""),
      description: try container.decodeDefault(String.self, forKey: .description, default: ""),
      sponsor: try container.decodeDefault(
        BenchmarkGSoCOrganization.self, forKey: .sponsor, default: .init()
      ),
      author: try container.decodeDefault(
        BenchmarkGSoCOrganization.self, forKey: .author, default: .init()
      )
    )
  }
}

extension BenchmarkGSoCOrganization {
  private enum CodingKeys: String, CodingKey {
    case name, disambiguatingDescription, description, url, logo
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      name: try container.decodeDefault(String.self, forKey: .name, default: ""),
      disambiguatingDescription: try container.decodeDefault(
        String.self, forKey: .disambiguatingDescription, default: ""
      ),
      description: try container.decodeDefault(String.self, forKey: .description, default: ""),
      url: try container.decodeDefault(String.self, forKey: .url, default: ""),
      logo: try container.decodeDefault(String.self, forKey: .logo, default: "")
    )
  }
}

extension BenchmarkGitHubPayload {
  private enum CodingKeys: String, CodingKey {
    case commits, distinct_size, ref, push_id, head, before, size
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      commits: try container.decodeDefault(
        [BenchmarkGitHubCommit].self, forKey: .commits, default: []
      ),
      distinct_size: try container.decodeDefault(Int.self, forKey: .distinct_size, default: 0),
      ref: try container.decodeDefault(String.self, forKey: .ref, default: ""),
      push_id: try container.decodeDefault(Int.self, forKey: .push_id, default: 0),
      head: try container.decodeDefault(String.self, forKey: .head, default: ""),
      before: try container.decodeDefault(String.self, forKey: .before, default: ""),
      size: try container.decodeDefault(Int.self, forKey: .size, default: 0)
    )
  }
}

// `entities.media` is present on only a minority of statuses in the corpus, and every other
// member of the `BenchmarkTwitterFull` tree is either always present or already optional, so this
// is the one place the tree needs a default-on-missing decode.
extension BenchmarkTwitterEntities {
  private enum CodingKeys: String, CodingKey {
    case hashtags, symbols, urls, user_mentions, media
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      hashtags: try container.decodeDefault(
        [BenchmarkTwitterHashtag].self, forKey: .hashtags, default: []
      ),
      symbols: try container.decodeDefault(
        [BenchmarkTwitterHashtag].self, forKey: .symbols, default: []
      ),
      urls: try container.decodeDefault(
        [BenchmarkTwitterURLEntity].self, forKey: .urls, default: []
      ),
      user_mentions: try container.decodeDefault(
        [BenchmarkTwitterUserMention].self, forKey: .user_mentions, default: []
      ),
      media: try container.decodeDefault(
        [BenchmarkTwitterMedia].self, forKey: .media, default: []
      )
    )
  }
}

extension BenchmarkContentBlock {
  private enum CodingKeys: String, CodingKey {
    case type, text, name
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      type: try container.decodeDefault(String.self, forKey: .type, default: ""),
      text: try container.decodeDefault(String.self, forKey: .text, default: ""),
      name: try container.decodeDefault(String.self, forKey: .name, default: "")
    )
  }
}

extension BenchmarkQwen3ToolArguments {
  private enum CodingKeys: String, CodingKey {
    case query, path, include, exclude, case_sensitive, max_results, context, edits
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      query: try container.decodeDefault(String.self, forKey: .query, default: ""),
      path: try container.decodeDefault(String.self, forKey: .path, default: ""),
      include: try container.decodeDefault([String].self, forKey: .include, default: []),
      exclude: try container.decodeDefault([String].self, forKey: .exclude, default: []),
      case_sensitive: try container.decodeDefault(
        Bool.self, forKey: .case_sensitive, default: false
      ),
      max_results: try container.decodeDefault(Int.self, forKey: .max_results, default: 0),
      context: try container.decodeDefault(
        BenchmarkQwen3SearchContext.self, forKey: .context, default: .init()
      ),
      edits: try container.decodeDefault(
        [BenchmarkQwen3WorkspaceEdit].self, forKey: .edits, default: []
      )
    )
  }
}
