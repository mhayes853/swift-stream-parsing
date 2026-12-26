import Benchmark
import Foundation
import StreamParsing
import StreamParsingCore

// `E2E stream`: a document arriving in pieces, an application looking at the value after each one,
// and the finished model at the end.

// MARK: - Arrival

/// How a document is cut up.
private enum E2EArrival {
  case fixed(Int)
  /// Pieces of `1...max` bytes from a seeded generator, so every run sees the same cuts.
  case varying(max: Int, seed: UInt64)

  var name: String {
    switch self {
    case .fixed(let size): "\(size)B chunks"
    case .varying(let max, _): "1-\(max)B chunks"
    }
  }

  /// Slices of the one buffer, so that holding 65,000 of them costs no allocation each.
  func chunks(of payload: [UInt8]) -> [ArraySlice<UInt8>] {
    var chunks = [ArraySlice<UInt8>]()
    let nextSize = self.sizes()
    var index = payload.startIndex
    while index < payload.endIndex {
      let end = min(index + nextSize(), payload.endIndex)
      chunks.append(payload[index..<end])
      index = end
    }
    return chunks
  }

  private func sizes() -> () -> Int {
    switch self {
    case .fixed(let size):
      return { size }
    case .varying(let max, var state):
      // SplitMix64.
      return {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return Int((z ^ (z >> 31)) % UInt64(max)) + 1
      }
    }
  }
}

// MARK: - Consumer

private final class Latest<Value> {
  var value: Value?
}

/// What the application does with each update.
private struct E2EConsumer<Model: StreamParseable> {
  let name: String
  let update: (borrowing PartialsStream<Model>) -> Void

  /// Ignores updates, so the distance from this row to the others is what observing costs.
  static var noReads: Self {
    Self(name: "no reads") { _ in }
  }

  /// Reads the fields a screen would show, in place.
  static func view(_ read: @escaping (borrowing Model.Partial.View) -> Void) -> Self {
    Self(name: "view") { stream in stream.withView { read($0) } }
  }

  /// Keeps the newest whole value, as an observable model would. Holding it means the next chunk
  /// writes to storage that is shared.
  static var snapshot: Self {
    let latest = Latest<Model.Partial>()
    return Self(name: "snapshot") { stream in latest.value = stream.current }
  }
}

// MARK: - Rows

private let updateLatency = BenchmarkMetric.custom(
  "Update (ns)",
  polarity: .prefersSmaller,
  useScalingFactor: false
)

private var latencyConfiguration: Benchmark.Configuration {
  var configuration = Benchmark.defaultConfiguration
  configuration.metrics = [updateLatency]
  return configuration
}

private func stream<Model: StreamParseable>(
  _ chunks: [ArraySlice<UInt8>],
  as type: Model.Type,
  update: (borrowing PartialsStream<Model>) -> Void
) throws -> Model {
  var stream = PartialsStream<Model>(from: .json())
  for chunk in chunks {
    try stream.next(chunk)
    update(stream)
  }
  return Model(orInitial: try stream.finishPartial())
}

private func addStreamRows<Model>(
  _ document: E2EDocument<Model>,
  read: @escaping (borrowing Model.Partial.View) -> Void
) {
  // Pieces the size of a few model tokens, and the size of a network packet.
  for arrival in [E2EArrival.varying(max: 32, seed: 1), .fixed(1_400)] {
    let chunks = arrival.chunks(of: document.payload)

    for consumer in [E2EConsumer<Model>.noReads, .view(read), .snapshot] {
      let row = "E2E stream \(document.name), \(arrival.name) - \(consumer.name)"

      Benchmark(row, configuration: endToEndConfiguration) { benchmark in
        measurePayloadThroughput(benchmark, payload: document.payload) {
          blackHole(expectParses {
            try stream(chunks, as: document.model, update: consumer.update)
          })
        }
      } setup: {
        document.check(row) {
          try stream(chunks, as: document.model, update: consumer.update)
        }
      }

      // The distribution over single updates. A row of its own, because reading the clock per
      // chunk would show in the throughput; and only for the larger chunks, because an update for
      // a smaller one lasts a few ticks of Apple silicon's 24 MHz clock.
      guard case .fixed = arrival else { continue }
      Benchmark("\(row) latency", configuration: latencyConfiguration) { benchmark in
        for _ in benchmark.scaledIterations {
          var last = DispatchTime.now().uptimeNanoseconds
          blackHole(expectParses {
            try stream(chunks, as: document.model) { partials in
              consumer.update(partials)
              let now = DispatchTime.now().uptimeNanoseconds
              benchmark.measurement(updateLatency, Int(now - last))
              last = DispatchTime.now().uptimeNanoseconds
            }
          })
        }
      }
    }
  }
}

// Functions rather than part of the closures below: Swift 6.4's lifetime checker rejects a
// subscript on a view that was unwrapped in the same scope, and accepts it through a `borrowing`
// parameter.
private func readNewestBlock(
  _ content: borrowing StreamArray<BenchmarkContentBlock.Partial>.View
) {
  if let block = content[content.count - 1] { blackHole(block.text?.value.utf8Count) }
}

private func readNewestEdit(
  _ edits: borrowing StreamArray<BenchmarkQwen3WorkspaceEdit.Partial>.View
) {
  if let edit = edits[edits.count - 1] { blackHole(edit.replacement?.value.utf8Count) }
}

func endToEndStreamingBenchmarks() {
  // The text being written.
  addStreamRows(E2EDocument(
    name: "LLM message", payload: Payloads.llmMessage, model: BenchmarkLLMMessage.self
  )) { view in
    if let content = view.content { readNewestBlock(content) }
  }
  // The edit being written.
  addStreamRows(E2EDocument(
    name: "Qwen 3 workspace edit tool call",
    payload: Payloads.qwen3WorkspaceEditToolCall,
    model: BenchmarkQwen3ToolCall.self
  )) { view in
    if let arguments = view.arguments {
      if let edits = arguments.edits { readNewestEdit(edits) }
    }
  }
  // How many findings there are so far.
  addStreamRows(E2EDocument(
    name: "Qwen 3 structured response",
    payload: Payloads.qwen3StructuredResponse,
    model: BenchmarkQwen3StructuredResponse.self
  )) { view in
    blackHole(view.findings?.count)
  }
}
