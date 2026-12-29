import Benchmark
import Foundation
import StreamParsing
import StreamParsingCore

// `yyjson_benchmark`'s corpus, because comparable parsers publish against it, plus the payloads an
// LLM produces. `Payloads.swift` says what each document covers.

// 16 KB is a full TLS record, the granularity a document this size arrives at. A smaller payload
// would be one slice, the bulk row under another name, so the chunked row is gated on size.
private let chunkSize = 16_384

private let realWorldPayloads: [(String, [UInt8])] = [
  ("Twitter", Payloads.twitter),
  ("Twitter escaped", Payloads.twitterEscaped),
  ("Twitter spaced", Payloads.twitterSpaced),
  ("Canada", Payloads.canada),
  ("CITM catalog", Payloads.citmCatalog),
  ("GSoC 2018", Payloads.gsoc2018),
  ("GitHub events", Payloads.githubEvents),
  ("LLM message", Payloads.llmMessage),
  ("Qwen 3 search tool call", Payloads.qwen3SearchToolCall),
  ("Qwen 3 workspace edit tool call", Payloads.qwen3WorkspaceEditToolCall),
  ("Qwen 3 structured response", Payloads.qwen3StructuredResponse),
  ("Mesh", Payloads.mesh)
]

// Capacity and storage alternatives only need a bulk control: their retention and snapshot rows
// still cover writes to shared storage.
private func addPartialBulkRow<Value: StreamParseable>(
  _ name: String, payload: [UInt8], as type: Value.Type
) {
  Benchmark("Real \(name) - bulk discarding", configuration: payloadConfiguration) { benchmark in
    measurePayloadThroughput(benchmark, payload: payload) {
      blackHole(expectParses { try streamBulkDiscarding(payload, as: Value.self) })
    }
  }
}

private func addRealWorldConvenienceRows<Value: StreamParseable>(
  _ name: String,
  payload: [UInt8],
  as type: Value.Type,
  includeByteByByte: Bool = false,
  includeReusedStream: Bool = false
) {
  addPartialBulkRow(name, payload: payload, as: type)

  // One stream re-armed between documents, as an agent loop would, for payloads small enough that
  // per-parse setup dominates. Not a headline row: those measure from-scratch parsing, allocations
  // included.
  if includeReusedStream {
    Benchmark(
      "Real \(name) - bulk discarding, reused stream", configuration: payloadConfiguration
    ) { benchmark in
      var stream = PartialsStream<Value>(from: .json())
      measurePayloadThroughput(benchmark, payload: payload) {
        blackHole(
          expectParses {
            try stream.next(payload)
            return try stream.finishAndReset(to: Value.Partial.streamInitialValue())
          }
        )
      }
    }
  }

  if payload.count > chunkSize {
    Benchmark("Real \(name) - 16KB chunks discarding", configuration: payloadConfiguration) {
      benchmark in
      measurePayloadThroughput(benchmark, payload: payload) {
        blackHole(
          expectParses {
            try streamDiscardingChunks(payload, chunk: chunkSize, as: Value.self)
          }
        )
      }
    }
  }

  if includeByteByByte {
    Benchmark("Real \(name) - byte by byte discarding", configuration: payloadConfiguration) {
      benchmark in
      measurePayloadThroughput(benchmark, payload: payload) {
        blackHole(expectParses { try streamDiscarding(payload, as: Value.self) })
      }
    }
  }
}

private func validateRealWorldModels() {
  // A model that silently stops matching turns a convenience benchmark into a discard benchmark.
  let twitter = expectParses {
    try streamBulkDiscarding(Payloads.twitter, as: BenchmarkTwitterMatched.Partial.self)
  }
  precondition(twitter.statuses?.count == 100)
  precondition(twitter.statuses?[0].user?.screen_name == "ayuu0123")
  let citm = expectParses {
    try streamBulkDiscarding(Payloads.citmCatalog, as: BenchmarkCITM.Partial.self)
  }
  precondition(citm.areaNames?.count == 17)
  precondition(citm.seatCategoryNames?.count == 64)
  precondition(citm.events?.count == 184)
  precondition(citm.performances?.count == 243)
  let llm = expectParses {
    try streamBulkDiscarding(Payloads.llmMessage, as: BenchmarkLLMMessage.Partial.self)
  }
  precondition(llm.content?.count == 636)
  precondition(llm.content?.lazy.filter { $0.type == "tool_use" }.count == 90)
  precondition(llm.stop_reason == "end_turn")
  let canada = expectParses {
    try streamBulkDiscarding(Payloads.canada, as: BenchmarkCanada.Partial.self)
  }
  precondition(canada.features?.count == 1)
  precondition(canada.features?[0].geometry?.coordinates?.count == 480)
  let canadaDynamic = expectParses {
    try streamBulkDiscarding(Payloads.canada, as: BenchmarkCanadaDynamic.Partial.self)
  }
  precondition(canadaDynamic.features?.count == 1)
  precondition(canadaDynamic.features?[0].geometry?.coordinates?.count == 480)
  let hintedCanada = expectParses {
    try streamBulkDiscarding(Payloads.canada, as: BenchmarkCanadaCapacityHint.Partial.self)
  }
  precondition(hintedCanada.features?.count == 1)
  precondition(hintedCanada.features?[0].geometry?.coordinates?.count == 480)
  let canadaStreamInitialValue = expectParses {
    try streamBulkDiscarding(
      Payloads.canada, as: BenchmarkCanadaStreamInitialValue.Partial.self
    )
  }
  precondition(canadaStreamInitialValue.features.count == 1)
  precondition(canadaStreamInitialValue.features[0].geometry.coordinates.count == 480)
  let gsoc = expectParses {
    try streamBulkDiscarding(
      Payloads.gsoc2018,
      as: StreamDictionary<BenchmarkGSoCProject.Partial>.self
    )
  }
  precondition(gsoc.count == 1_264)
  precondition(gsoc["0"]?.description?.isEmpty == false)
  let longDescriptions = gsoc.lazy.filter {
    ($0.value.description?.utf8Count ?? 0) > 64
  }
  precondition(longDescriptions.count == 1_236)
  let hintedGSoC = expectParses {
    try streamBulkDiscarding(
      Payloads.gsoc2018,
      as: StreamDictionary<BenchmarkGSoCProjectStringCapacity.Partial>.self
    )
  }
  precondition(hintedGSoC.count == 1_264)
  precondition(hintedGSoC["0"]?.description?.isEmpty == false)
  let mesh = expectParses {
    try streamBulkDiscarding(Payloads.mesh, as: BenchmarkMesh.Partial.self)
  }
  precondition(mesh.positions?.count == 10_800)
  precondition(mesh.normals?.count == 10_800)
  precondition(mesh.indices?.count == 33_408)
  precondition(mesh.colors?.count == 3_600)
  precondition(mesh.batches?.count == 1)
  let meshDynamic = expectParses {
    try streamBulkDiscarding(Payloads.mesh, as: BenchmarkMeshDynamic.Partial.self)
  }
  precondition(meshDynamic.influences?.count == 3_600)
  let hintedMesh = expectParses {
    try streamBulkDiscarding(Payloads.mesh, as: BenchmarkMeshCapacityHint.Partial.self)
  }
  precondition(hintedMesh.positions?.count == 10_800)
  precondition(hintedMesh.normals?.count == 10_800)
  precondition(hintedMesh.indices?.count == 33_408)
  precondition(hintedMesh.colors?.count == 3_600)
  precondition(hintedMesh.batches?.count == 1)
  let github = expectParses {
    try streamBulkDiscarding(
      Payloads.githubEvents,
      as: StreamArray<BenchmarkGitHubEvent.Partial>.self
    )
  }
  precondition(github.count == 30)
  precondition(github[0].actor?.login?.isEmpty == false)
  let qwenSearch = expectParses {
    try streamBulkDiscarding(
      Payloads.qwen3SearchToolCall,
      as: BenchmarkQwen3ToolCall.Partial.self
    )
  }
  precondition(qwenSearch.name == "search_code")
  precondition(qwenSearch.arguments?.include?.count == 12)
  precondition(qwenSearch.arguments?.context?.languages?.count == 4)
  let qwenEdit = expectParses {
    try streamBulkDiscarding(
      Payloads.qwen3WorkspaceEditToolCall,
      as: BenchmarkQwen3ToolCall.Partial.self
    )
  }
  precondition(qwenEdit.name == "apply_workspace_edits")
  precondition(qwenEdit.arguments?.edits?.count == 96)
  precondition(qwenEdit.arguments?.edits?[0].replacement?.isEmpty == false)
  let qwenStructured = expectParses {
    try streamBulkDiscarding(
      Payloads.qwen3StructuredResponse,
      as: BenchmarkQwen3StructuredResponse.Partial.self
    )
  }
  precondition(qwenStructured.findings?.count == 36)
  precondition(qwenStructured.recommendation?.steps?.count == 5)
  let twitterValue = expectParses {
    try streamBulkDiscarding(Payloads.twitter, as: StreamValue.self)
  }
  precondition(twitterValue["statuses"]?.arrayValue?.count == 100)
  precondition(twitterValue["statuses"]?[0]?["user"]?["screen_name"]?.stringValue == "ayuu0123")
}

private func addRealWorldFastRows() {
  for (name, payload) in realWorldPayloads {
    Benchmark("Real \(name) - bulk", configuration: payloadConfiguration) { benchmark in
      measurePayloadThroughput(benchmark, payload: payload) {
        blackHole(expectParses { try runFastParser(payload, chunk: .max) })
      }
    }

    if payload.count > chunkSize {
      Benchmark("Real \(name) - 16KB chunks", configuration: payloadConfiguration) { benchmark in
        measurePayloadThroughput(benchmark, payload: payload) {
          blackHole(expectParses { try runFastParser(payload, chunk: chunkSize) })
        }
      }
    }
  }

  // Byte by byte only on the two documents hardest for the resume path; on the others it would
  // measure the same per-byte state machine again.
  for (name, payload) in [
    ("Twitter escaped", Payloads.twitterEscaped),
    ("LLM message", Payloads.llmMessage)
  ] {
    Benchmark("Real \(name) - byte by byte", configuration: payloadConfiguration) { benchmark in
      measurePayloadThroughput(benchmark, payload: payload) {
        blackHole(expectParses { try runFastParserByteAtATime(payload) })
      }
    }
  }
}

private func addAllRealWorldConvenienceRows() {
  addRealWorldBaselineConvenienceRows()
  addRealWorldCapacityConvenienceRows()
  addRealWorldStringStorageRows()
  addRealWorldStreamValueRows()
}

// No model: every value is retained in a `StreamValue` tree. Compare with the `JSONSerialization`
// row beside each one, not with the matched-model rows, which skip what the model does not declare.
// Byte by byte is on the LLM message because tool arguments of unknown shape arrive that way, and
// it is the worst case for the per-call write-back of the open containers.
private func addRealWorldStreamValueRows() {
  for (name, payload, byteByByte) in [
    ("Twitter", Payloads.twitter, false),
    ("Canada", Payloads.canada, false),
    ("CITM catalog", Payloads.citmCatalog, false),
    ("GSoC 2018", Payloads.gsoc2018, false),
    ("GitHub events", Payloads.githubEvents, false),
    ("LLM message", Payloads.llmMessage, true),
    ("Qwen 3 workspace edit tool call", Payloads.qwen3WorkspaceEditToolCall, true),
    ("Mesh", Payloads.mesh, false)
  ] {
    addRealWorldConvenienceRows(
      "\(name) StreamValue",
      payload: payload,
      as: StreamValue.self,
      includeByteByByte: byteByByte
    )

    let data = Data(payload)
    Benchmark("Real \(name) StreamValue - JSONSerialization", configuration: payloadConfiguration) {
      benchmark in
      measurePayloadThroughput(benchmark, payload: payload) {
        blackHole(expectParses { try JSONSerialization.jsonObject(with: data) })
      }
    }
  }
}

private func addRealWorldBaselineConvenienceRows() {
  addRealWorldConvenienceRows(
    "Twitter",
    payload: Payloads.twitter,
    as: BenchmarkTwitterMatched.Partial.self
  )
  addRealWorldConvenienceRows(
    "Twitter escaped",
    payload: Payloads.twitterEscaped,
    as: BenchmarkTwitterMatched.Partial.self,
    includeByteByByte: true
  )
  addRealWorldConvenienceRows(
    "Twitter spaced",
    payload: Payloads.twitterSpaced,
    as: BenchmarkTwitterMatched.Partial.self
  )
  addRealWorldConvenienceRows(
    "Twitter full",
    payload: Payloads.twitter,
    as: BenchmarkTwitterFull.Partial.self
  )
  addRealWorldConvenienceRows(
    "Canada",
    payload: Payloads.canada,
    as: BenchmarkCanada.Partial.self
  )
  addPartialBulkRow(
    "Canada dynamic coordinates",
    payload: Payloads.canada,
    as: BenchmarkCanadaDynamic.Partial.self
  )
  addPartialBulkRow(
    "Canada streamInitialValue",
    payload: Payloads.canada,
    as: BenchmarkCanadaStreamInitialValue.Partial.self
  )
  addRealWorldConvenienceRows(
    "CITM catalog",
    payload: Payloads.citmCatalog,
    as: BenchmarkCITM.Partial.self
  )
  addRealWorldConvenienceRows(
    "GSoC 2018",
    payload: Payloads.gsoc2018,
    as: StreamDictionary<BenchmarkGSoCProject.Partial>.self
  )
  addRealWorldConvenienceRows(
    "GitHub events",
    payload: Payloads.githubEvents,
    as: StreamArray<BenchmarkGitHubEvent.Partial>.self
  )
  addRealWorldConvenienceRows(
    "LLM message",
    payload: Payloads.llmMessage,
    as: BenchmarkLLMMessage.Partial.self,
    includeByteByByte: true
  )
  addRealWorldConvenienceRows(
    "Qwen 3 search tool call",
    payload: Payloads.qwen3SearchToolCall,
    as: BenchmarkQwen3ToolCall.Partial.self,
    includeByteByByte: true,
    includeReusedStream: true
  )
  addRealWorldConvenienceRows(
    "Qwen 3 workspace edit tool call",
    payload: Payloads.qwen3WorkspaceEditToolCall,
    as: BenchmarkQwen3ToolCall.Partial.self,
    includeByteByByte: true,
    includeReusedStream: true
  )
  addRealWorldConvenienceRows(
    "Qwen 3 structured response",
    payload: Payloads.qwen3StructuredResponse,
    as: BenchmarkQwen3StructuredResponse.Partial.self,
    includeByteByByte: true,
    includeReusedStream: true
  )
  addRealWorldConvenienceRows(
    "Mesh",
    payload: Payloads.mesh,
    as: BenchmarkMesh.Partial.self
  )
  addPartialBulkRow(
    "Mesh dynamic influences",
    payload: Payloads.mesh,
    as: BenchmarkMeshDynamic.Partial.self
  )
}

private func addRealWorldCapacityConvenienceRows() {
  addPartialBulkRow(
    "Canada capacity hint",
    payload: Payloads.canada,
    as: BenchmarkCanadaCapacityHint.Partial.self
  )
  addPartialBulkRow(
    "GSoC 2018 string capacity hint",
    payload: Payloads.gsoc2018,
    as: StreamDictionary<BenchmarkGSoCProjectStringCapacity.Partial>.self
  )
  addPartialBulkRow(
    "LLM message string capacity hint",
    payload: Payloads.llmMessage,
    as: BenchmarkLLMMessageStringCapacity.Partial.self
  )
  addPartialBulkRow(
    "Mesh capacity hint",
    payload: Payloads.mesh,
    as: BenchmarkMeshCapacityHint.Partial.self
  )
}

// Read against `Twitter full` and `LLM message`: the cost of storing each string as a Swift
// `String`. The snapshot rows are the case `.string` documents as quadratic, a `current` per chunk
// forcing the next append to copy the whole string.
private func addRealWorldStringStorageRows() {
  addPartialBulkRow(
    "Twitter full String storage",
    payload: Payloads.twitter,
    as: BenchmarkStringStorageTwitterFull.Partial.self
  )
  addPartialBulkRow(
    "LLM message String storage",
    payload: Payloads.llmMessage,
    as: BenchmarkStringStorageLLMMessage.Partial.self
  )
  for chunk in [1_400, 16_384] {
    Benchmark(
      "Real LLM message String storage - snapshot per \(chunk)B chunk",
      configuration: payloadConfiguration
    ) { benchmark in
      measurePayloadThroughput(benchmark, payload: Payloads.llmMessage) {
        blackHole(
          expectParses {
            try streamSnapshottingChunks(
              Payloads.llmMessage,
              chunk: chunk,
              as: BenchmarkStringStorageLLMMessage.Partial.self
            )
          }
        )
      }
    }
  }
}

// A TLS record under an Ethernet MTU and a full one: the sizes a streamed document arrives in.
private func addRealWorldViewRows() {
  for chunk in [1_400, 16_384] {
    addRealWorldViewRows(for: chunk)
  }
}

private func addRealWorldViewRows(for chunk: Int) {
  Benchmark(
    "Real LLM message - view read per \(chunk)B chunk",
    configuration: payloadConfiguration
  ) { benchmark in
    measurePayloadThroughput(benchmark, payload: Payloads.llmMessage) {
      blackHole(
        expectParses {
          try streamViewingChunks(
            Payloads.llmMessage,
            chunk: chunk,
            as: BenchmarkLLMMessage.Partial.self
          ) { blackHole($0.stop_reason?.value) }
        }
      )
    }
  }

  Benchmark(
    "Real LLM message - snapshot per \(chunk)B chunk",
    configuration: payloadConfiguration
  ) { benchmark in
    measurePayloadThroughput(benchmark, payload: Payloads.llmMessage) {
      blackHole(
        expectParses {
          try streamSnapshottingChunks(
            Payloads.llmMessage,
            chunk: chunk,
            as: BenchmarkLLMMessage.Partial.self
          )
        }
      )
    }
  }
}

func realWorldBenchmarks() {
  validateRealWorldModels()
  addRealWorldFastRows()
  addAllRealWorldConvenienceRows()
  addRealWorldViewRows()
}
