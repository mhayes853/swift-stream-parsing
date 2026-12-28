import Foundation
import PartialJSONDecoder
import StreamParsing

// JSONDecoder needs an ordinary Decodable model for each prefix. Keep the full Qwen shapes
// from Models.swift, with every field optional down to the leaves. Decoding only the field
// on screen would turn this into a different workload.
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

/// Read the same field from a repaired prefix and from the final model. The last arrival
/// decodes straight into the final type so the competitor never has to decode it twice.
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
        observe(try prefix(decoder, buffer))
      }
    }
    buffer.append(contentsOf: chunks.last!)
    let result = try decoder.decode(Model.self, from: buffer)
    precondition(result.isComplete, "The final document still needed repair")
    observe(final(result.value))
    return result.value
  }
}

extension E2ERepair where Model == BenchmarkQwen3ToolCall {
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
