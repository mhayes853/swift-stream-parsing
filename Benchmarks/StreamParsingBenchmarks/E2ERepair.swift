import Foundation
import PartialJSONDecoder
import StreamParsing

// Full shapes from `Models.swift` with all-optional leaves so incomplete prefixes decode at parity.
private struct ToolCallPrefix: Decodable {
  let name: String?
  let arguments: Arguments?

  struct Arguments: Decodable {
    let query: String?
    let path: String?
    let include: [String]?
    let exclude: [String]?
    let case_sensitive: Bool?
    let max_results: Int?
    let context: Context?
    let edits: [Edit]?
  }

  struct Context: Decodable {
    let before: Int?
    let after: Int?
    let languages: [String]?
  }

  struct Edit: Decodable {
    let path: String?
    let line: Int?
    let delete_count: Int?
    let replacement: String?
    let reason: String?
  }
}

private struct ResponsePrefix: Decodable {
  let summary: String?
  let findings: [Finding]?
  let recommendation: Recommendation?

  struct Finding: Decodable {
    let id: String?
    let severity: String?
    let path: String?
    let line: Int?
    let title: String?
    let detail: String?
    let tags: [String]?
  }

  struct Recommendation: Decodable {
    let decision: String?
    let confidence: Double?
    let steps: [String]?
  }
}

// swiftlint:disable identifier_name
private struct TweetsPrefix: Decodable {
  let statuses: [Tweet]?

  struct Tweet: Decodable {
    let id: Int?
    let text: String?
    let user: User?
  }

  struct User: Decodable {
    let name: String?
    let screen_name: String?
    let followers_count: Int?
  }
}

private struct EventPrefix: Decodable {
  let type: String?
  let created_at: String?
  let actor: Actor?
  let repo: Repository?
  let payload: Payload?
  let id: String?

  struct Actor: Decodable {
    let gravatar_id: String?
    let login: String?
    let avatar_url: String?
    let url: String?
    let id: Int?
  }

  struct Repository: Decodable {
    let url: String?
    let id: Int?
    let name: String?
  }

  struct Payload: Decodable {
    let commits: [Commit]?
    let distinct_size: Int?
    let ref: String?
    let push_id: Int?
    let head: String?
    let before: String?
    let size: Int?
  }

  struct Commit: Decodable {
    let url: String?
    let message: String?
    let distinct: Bool?
    let sha: String?
    let author: Author?
  }

  struct Author: Decodable {
    let email: String?
    let name: String?
  }
}

private struct MessagePrefix: Decodable {
  let id: String?
  let role: String?
  let model: String?
  let content: [Block]?
  let stop_reason: String?
  let usage: Usage?

  struct Block: Decodable {
    let type: String?
    let text: String?
    let name: String?
  }

  struct Usage: Decodable {
    let input_tokens: Int?
    let output_tokens: Int?
  }
}
// swiftlint:enable identifier_name

private extension Data {
  // PartialJSONDecoder rejects truncated UTF-8, so drop any incomplete trailing scalar.
  var wholeCharacters: Data {
    var start = endIndex
    for _ in 0..<Swift.min(3, count) {
      start -= 1
      let byte = self[start]
      if byte < 0x80 { break }
      if byte >= 0xC0 {
        let length = byte >= 0xF0 ? 4 : byte >= 0xE0 ? 3 : 2
        return endIndex - start < length ? self[..<start] : self
      }
    }
    return self
  }
}

// Final chunk decodes straight into `Model` so the competitor never decodes the full document twice.
struct E2ERepair<Model: Decodable> {
  let prefix: (PartialJSONDecoder, Data) throws -> Int?
  let final: (Model) -> Int?

  func replay(
    _ chunks: [ArraySlice<UInt8>], every interval: Int, observe: (Int?) -> Void
  ) throws -> Model {
    let decoder = PartialJSONDecoder()
    var buffer = Data()
    for (index, chunk) in chunks.dropLast().enumerated() {
      buffer.append(contentsOf: chunk)
      if (index + 1).isMultiple(of: interval) {
        observe(try prefix(decoder, buffer.wholeCharacters))
      }
    }
    buffer.append(contentsOf: chunks.last!)
    let result = try decoder.decode(Model.self, from: buffer)
    precondition(result.isComplete, "The final document still needed repair")
    observe(final(result.value))
    return result.value
  }
}

extension E2ERepair where Model == BenchmarkTwitterMatched {
  static var tweets: Self {
    Self { decoder, data in
      try decoder.decode(TweetsPrefix.self, from: data).value.statuses?.last?.text?.utf8.count
    } final: { $0.statuses.last?.text.utf8.count }
  }
}

extension E2ERepair where Model == [BenchmarkGitHubEvent] {
  static var events: Self {
    Self { decoder, data in
      try decoder.decode([EventPrefix].self, from: data).value.last?.repo?.name?.utf8.count
    } final: { $0.last?.repo.name.utf8.count }
  }
}

extension E2ERepair where Model == BenchmarkLLMMessage {
  static var message: Self {
    Self { decoder, data in
      try decoder.decode(MessagePrefix.self, from: data).value.content?.last?.text?.utf8.count
    } final: { $0.content.last?.text.utf8.count }
  }
}

extension E2ERepair where Model == BenchmarkQwen3ToolCall {
  static var search: Self {
    Self { decoder, data in
      try decoder.decode(ToolCallPrefix.self, from: data).value.arguments?.include?.count
    } final: { $0.arguments.include.count }
  }

  static var workspaceEdit: Self {
    Self { decoder, data in
      let call = try decoder.decode(ToolCallPrefix.self, from: data).value
      return call.arguments?.edits?.last?.replacement?.utf8.count
    } final: { $0.arguments.edits.last?.replacement.utf8.count }
  }
}

extension E2ERepair where Model == BenchmarkQwen3StructuredResponse {
  static var response: Self {
    Self { decoder, data in
      try decoder.decode(ResponsePrefix.self, from: data).value.findings?.count
    } final: { $0.findings.count }
  }
}
