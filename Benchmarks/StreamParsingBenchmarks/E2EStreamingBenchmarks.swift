import Benchmark
import Foundation
import StreamParsing
import StreamParsingCore

// `E2E stream`: a document arriving in pieces, an application looking at the value after each one,
// and the finished model at the end.

// MARK: - Arrival

/// How a document is cut up.
private enum E2EArrival: Equatable {
  case fixed(Int)
  /// Pieces of `1...max` bytes from a seeded generator, so every run sees the same cuts.
  case varying(max: Int, seed: UInt64)

  /// A few model tokens at a time.
  static let tokens = Self.varying(max: 32, seed: 1)
  /// About one network packet at a time.
  static let packets = Self.fixed(1_400)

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

private enum E2EConsumer: String {
  case noReads = "no reads"
  case view
  case snapshot
  case repair = "PartialJSONDecoder"
}

private struct Playback<Model: StreamParseable & Decodable> {
  let chunks: [ArraySlice<UInt8>]
  let interval: Int
  let view: (borrowing Model.Partial.View) -> Int?
  let snapshot: (Model.Partial) -> Int?
  let repair: E2ERepair<Model>?

  var updates: Int { (chunks.count + interval - 1) / interval }

  func run(_ consumer: E2EConsumer, observe: (Int?) -> Void) throws -> Model {
    if consumer == .repair {
      guard let repair else { preconditionFailure("Missing repair decoder") }
      return try repair.replay(chunks, every: interval, observe: observe)
    }

    var stream = PartialsStream<Model>(from: .json())
    var latest: Model.Partial?
    for (index, chunk) in chunks.enumerated() {
      try stream.next(chunk)
      // Coalesce observations only. All bytes still arrive on the original schedule.
      guard (index + 1).isMultiple(of: interval) || index == chunks.count - 1 else { continue }
      switch consumer {
      case .noReads:
        observe(nil)
      case .view:
        observe(stream.withView(view))
      case .snapshot:
        // Keep the previous snapshot alive through the next write, as a UI would.
        withExtendedLifetime(latest) {}
        let current = stream.current
        observe(snapshot(current))
        latest = current
      case .repair:
        preconditionFailure()
      }
    }
    return Model(orInitial: try stream.finishPartial())
  }

  // Compare every observation, including nil, outside the timer. An error on an incomplete
  // prefix must fail the row instead of letting it win by skipping work.
  func check(_ row: String, consumer: E2EConsumer) throws -> Model {
    guard consumer != .noReads else { return try run(consumer) { _ in } }
    var expected: [Int?] = []
    _ = try run(consumer == .snapshot ? .view : .snapshot) { expected.append($0) }
    var actual: [Int?] = []
    let result = try run(consumer) { actual.append($0) }
    precondition(actual.count == updates, "\(row): missing update")
    precondition(actual == expected, "\(row): different observations")
    return result
  }
}

// MARK: - Rows

private let updateLatency = BenchmarkMetric.custom(
  "Update (ns)",
  polarity: .prefersSmaller,
  useScalingFactor: false
)

/// The time for a whole document, including the final model, over the updates it arrived in.
/// Documents of 1 KB and 3 MB can be read against each other this way.
private let averageUpdate = BenchmarkMetric.custom(
  "Average update (ns)",
  polarity: .prefersSmaller,
  useScalingFactor: false
)

private var latencyConfiguration: Benchmark.Configuration {
  var configuration = Benchmark.defaultConfiguration
  configuration.metrics = [updateLatency]
  configuration.units[updateLatency] = .count
  return configuration
}

/// Adds the rows for a document under one arrival, read after every chunk.
///
/// `diagnostics` adds the other arrival, reads at every 16 chunks, the control without reads
/// and the latency of individual updates.
private func addStreamRows<Model>(
  _ document: E2EDocument<Model>,
  arrival published: E2EArrival,
  diagnostics: Bool = false,
  view: @escaping (borrowing Model.Partial.View) -> Int?,
  snapshot: @escaping (Model.Partial) -> Int?,
  repair: E2ERepair<Model>? = nil
) {
  for arrival in diagnostics ? [E2EArrival.tokens, .packets] : [published] {
    let chunks = arrival.chunks(of: document.payload)
    let competitor = arrival == published ? repair : nil
    let coalesces = diagnostics && competitor != nil && arrival == .tokens
    for interval in coalesces ? [1, 16] : [1] {
      let playback = Playback<Model>(
        chunks: chunks, interval: interval, view: view, snapshot: snapshot, repair: competitor
      )
      var consumers: [E2EConsumer] = [.view, .snapshot]
      if diagnostics && interval == 1 { consumers.append(.noReads) }
      if competitor != nil { consumers.append(.repair) }
      for consumer in consumers {
        let suffix = interval == 1 ? "" : " every \(interval) chunks"
        let row = "E2E stream \(document.name), \(arrival.name) - \(consumer.rawValue)\(suffix)"
        var configuration = Benchmark.defaultConfiguration
        configuration.metrics += [.throughput, payloadKilobytesPerSecond, averageUpdate]
        // Otherwise BenchmarkTool prints some rows in thousands alongside unscaled rows.
        configuration.units[payloadKilobytesPerSecond] = .count
        configuration.units[averageUpdate] = .count
        // One pass takes 10 seconds or more. The check in `setup` has already made one.
        if consumer == .repair && document.payload.count > 500_000 {
          configuration.warmupIterations = 0
        }
        Benchmark(row, configuration: configuration) { benchmark in
          let elapsed = measurePayloadThroughput(
            benchmark, payload: document.payload, inKilobytes: true
          ) {
            blackHole(expectParses {
              try playback.run(consumer) { blackHole($0) }
            })
          }
          let updates = playback.updates * benchmark.scaledIterations.count
          benchmark.measurement(averageUpdate, Int(elapsed) / updates)
        } setup: {
          document.check(row) { try playback.check(row, consumer: consumer) }
        }

        // Keep per-chunk clocks out of throughput. Small updates last only a few clock ticks.
        guard diagnostics, arrival == .packets, consumer != .repair else { continue }
        Benchmark("\(row) latency", configuration: latencyConfiguration) { benchmark in
          for _ in benchmark.scaledIterations {
            var last = DispatchTime.now().uptimeNanoseconds
            blackHole(expectParses {
              try playback.run(consumer) { observation in
                blackHole(observation)
                let now = DispatchTime.now().uptimeNanoseconds
                benchmark.measurement(updateLatency, Int(now - last))
                last = DispatchTime.now().uptimeNanoseconds
              }
            })
          }
        } setup: {
          document.check(row) { try playback.check(row, consumer: consumer) }
        }
      }
    }
  }
}

// Swift 6.4's lifetime checker accepts the subscript through a borrowing parameter.
private func readNewestBlock(
  _ content: borrowing StreamArray<BenchmarkContentBlock.Partial>.View
) -> Int? {
  guard let block = content[content.count - 1] else { return nil }
  return block.text?.value.utf8Count
}

private func readNewestEdit(
  _ edits: borrowing StreamArray<BenchmarkQwen3WorkspaceEdit.Partial>.View
) -> Int? {
  guard let edit = edits[edits.count - 1] else { return nil }
  return edit.replacement?.value.utf8Count
}

private func readNewestTweet(
  _ tweets: borrowing StreamArray<BenchmarkTweetMatched.Partial>.View
) -> Int? {
  guard let tweet = tweets[tweets.count - 1] else { return nil }
  return tweet.text?.value.utf8Count
}

private func readNewestRepository(
  _ events: borrowing StreamArray<BenchmarkGitHubEvent.Partial>.View
) -> Int? {
  guard let event = events[events.count - 1], let repo = event.repo else { return nil }
  return repo.name?.value.utf8Count
}

private func readNewestOutline(
  _ features: borrowing StreamArray<BenchmarkCanadaFeature.Partial>.View
) -> Int? {
  guard let feature = features[features.count - 1], let geometry = feature.geometry else {
    return nil
  }
  return geometry.coordinates?.count
}

// PartialJSONDecoder decodes the accumulated prefix at every update, so its time grows with the
// square of the document. It has no row where one pass takes longer than a minute: Canada, CITM
// catalog, GSoC 2018 and Mesh. It has none for Twitter either. Version 1.0.2 walks the text by
// `Character`, and one string there starts with U+FF9F, which joins the opening quote. Every
// prefix that contains it fails to decode.
func endToEndStreamingBenchmarks() {
  let tweets: [(String, [UInt8], E2ERepair<BenchmarkTwitterMatched>?)] = [
    ("Twitter", Payloads.twitter, nil),
    ("Twitter escaped", Payloads.twitterEscaped, .tweets)
  ]
  for (name, payload, repair) in tweets {
    addStreamRows(
      E2EDocument(name: name, payload: payload, model: BenchmarkTwitterMatched.self),
      arrival: .packets,
      view: { view in
        guard let statuses = view.statuses else { return nil }
        return readNewestTweet(statuses)
      },
      snapshot: { $0.statuses?.last?.text?.utf8Count },
      repair: repair
    )
  }
  addStreamRows(
    E2EDocument(name: "Canada", payload: Payloads.canada, model: BenchmarkCanada.self),
    arrival: .packets,
    view: { view in
      guard let features = view.features else { return nil }
      return readNewestOutline(features)
    },
    snapshot: { $0.features?.last?.geometry?.coordinates?.count }
  )
  addStreamRows(
    E2EDocument(name: "CITM catalog", payload: Payloads.citmCatalog, model: BenchmarkCITM.self),
    arrival: .packets,
    view: { $0.performances?.count },
    snapshot: { $0.performances?.count }
  )
  addStreamRows(
    E2EDocument(
      name: "GSoC 2018", payload: Payloads.gsoc2018, model: [String: BenchmarkGSoCProject].self
    ),
    arrival: .packets,
    view: { $0.count },
    snapshot: { $0.count }
  )
  addStreamRows(
    E2EDocument(
      name: "GitHub events", payload: Payloads.githubEvents, model: [BenchmarkGitHubEvent].self
    ),
    arrival: .packets,
    view: { readNewestRepository($0) },
    snapshot: { $0.last?.repo?.name?.utf8Count },
    repair: .events
  )
  addStreamRows(
    E2EDocument(name: "LLM message", payload: Payloads.llmMessage, model: BenchmarkLLMMessage.self),
    arrival: .packets,
    diagnostics: true,
    view: { view in
      guard let content = view.content else { return nil }
      return readNewestBlock(content)
    },
    snapshot: { $0.content?.last?.text?.utf8Count },
    repair: .message
  )
  addStreamRows(
    E2EDocument(name: "Mesh", payload: Payloads.mesh, model: BenchmarkMesh.self),
    arrival: .packets,
    view: { $0.positions?.count },
    snapshot: { $0.positions?.count }
  )
  addStreamRows(
    E2EDocument(
      name: "Qwen 3 search tool call",
      payload: Payloads.qwen3SearchToolCall,
      model: BenchmarkQwen3ToolCall.self
    ),
    arrival: .tokens,
    view: { view in
      guard let arguments = view.arguments else { return nil }
      return arguments.include?.count
    },
    snapshot: { $0.arguments?.include?.count },
    repair: .search
  )
  addStreamRows(
    E2EDocument(
      name: "Qwen 3 workspace edit tool call",
      payload: Payloads.qwen3WorkspaceEditToolCall,
      model: BenchmarkQwen3ToolCall.self
    ),
    arrival: .tokens,
    diagnostics: true,
    view: { view in
      guard let arguments = view.arguments, let edits = arguments.edits else { return nil }
      return readNewestEdit(edits)
    },
    snapshot: { $0.arguments?.edits?.last?.replacement?.utf8Count },
    repair: .workspaceEdit
  )
  addStreamRows(
    E2EDocument(
      name: "Qwen 3 structured response",
      payload: Payloads.qwen3StructuredResponse,
      model: BenchmarkQwen3StructuredResponse.self
    ),
    arrival: .tokens,
    diagnostics: true,
    view: { $0.findings?.count },
    snapshot: { $0.findings?.count },
    repair: .response
  )
}
