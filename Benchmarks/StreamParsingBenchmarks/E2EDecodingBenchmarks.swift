import Benchmark
import Foundation
import StreamParsing
import YYJSON

// `E2E decode`: a whole document in, an ordinary Swift model out. Every decoder is handed the same
// `Data` and has to produce an equal value of the same type, so unlike a `Real` row, which stops at
// a counting sink or a `Partial`, these rows can be read against each other.

/// One document, and the model every decoder has to produce from it.
struct E2EDocument<Model: StreamParseable & Decodable & Equatable> {
  let name: String
  let payload: [UInt8]
  let model: Model.Type

  /// Traps unless `result` is the value `JSONDecoder` gets out of the document.
  ///
  /// Called from a row's `setup`, which runs untimed in the process that measures the row.
  /// Every process registers every row, so checking there would decode the corpus once per row.
  func check(_ row: String, _ result: () throws -> Model) {
    let reference = expectParses { try JSONDecoder().decode(model, from: Data(payload)) }
    precondition(expectParses(result) == reference, "\(row): not the value JSONDecoder produces")
  }
}

/// `payloadConfiguration` without the retain and release counts. Counting them hooks every retain and
/// release in the process, which costs the most in whichever library does the most of them.
var endToEndConfiguration: Benchmark.Configuration {
  var configuration = payloadConfiguration
  configuration.metrics.removeAll { $0 == .retainCount || $0 == .releaseCount }
  return configuration
}

private enum E2EDecoder: String, CaseIterable {
  case streamParsing = "StreamParsing"
  case foundation = "JSONDecoder"
  case yyjson = "swift-yyjson"

  func decode<Model: StreamParseable & Decodable>(
    _ type: Model.Type
  ) -> (Data) throws -> Model {
    switch self {
    case .streamParsing:
      return { data in
        var stream = PartialsStream<Model>(from: .json())
        try stream.next(data)
        // Absent members take their defaults, as they do in the models' `init(from:)`
        // (`CodableRealWorldBenchmarks.swift`). A strict `finish()` would throw on them.
        return Model(orInitial: try stream.finishPartial())
      }
    case .foundation:
      let decoder = JSONDecoder()
      return { try decoder.decode(type, from: $0) }
    case .yyjson:
      let decoder = YYJSONDecoder()
      return { try decoder.decode(type, from: $0) }
    }
  }
}

private func addDecodeRows<Model>(_ document: E2EDocument<Model>) {
  let data = Data(document.payload)

  for decoder in E2EDecoder.allCases {
    let decode = decoder.decode(document.model)
    let row = "E2E decode \(document.name) - \(decoder.rawValue)"

    Benchmark(row, configuration: endToEndConfiguration) { benchmark in
      measurePayloadThroughput(benchmark, payload: document.payload) {
        blackHole(expectParses { try decode(data) })
      }
    } setup: {
      document.check(row) { try decode(data) }
    }
  }
}

func endToEndDecodingBenchmarks() {
  addDecodeRows(E2EDocument(
    name: "Twitter", payload: Payloads.twitter, model: BenchmarkTwitterMatched.self
  ))
  addDecodeRows(E2EDocument(
    name: "Twitter escaped", payload: Payloads.twitterEscaped, model: BenchmarkTwitterMatched.self
  ))
  addDecodeRows(E2EDocument(
    name: "Twitter full", payload: Payloads.twitter, model: BenchmarkTwitterFull.self
  ))
  addDecodeRows(E2EDocument(
    name: "Canada", payload: Payloads.canada, model: BenchmarkCanada.self
  ))
  addDecodeRows(E2EDocument(
    name: "CITM catalog", payload: Payloads.citmCatalog, model: BenchmarkCITM.self
  ))
  addDecodeRows(E2EDocument(
    name: "GSoC 2018", payload: Payloads.gsoc2018, model: [String: BenchmarkGSoCProject].self
  ))
  addDecodeRows(E2EDocument(
    name: "GitHub events", payload: Payloads.githubEvents, model: [BenchmarkGitHubEvent].self
  ))
  addDecodeRows(E2EDocument(
    name: "LLM message", payload: Payloads.llmMessage, model: BenchmarkLLMMessage.self
  ))
  addDecodeRows(E2EDocument(
    name: "Qwen 3 search tool call",
    payload: Payloads.qwen3SearchToolCall,
    model: BenchmarkQwen3ToolCall.self
  ))
  addDecodeRows(E2EDocument(
    name: "Qwen 3 workspace edit tool call",
    payload: Payloads.qwen3WorkspaceEditToolCall,
    model: BenchmarkQwen3ToolCall.self
  ))
  addDecodeRows(E2EDocument(
    name: "Qwen 3 structured response",
    payload: Payloads.qwen3StructuredResponse,
    model: BenchmarkQwen3StructuredResponse.self
  ))
  addDecodeRows(E2EDocument(
    name: "Mesh", payload: Payloads.mesh, model: BenchmarkMesh.self
  ))
}
