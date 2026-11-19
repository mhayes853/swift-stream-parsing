import Benchmark
import Foundation
import StreamParsing
import StreamParsingCore

// The Foundation conversions beside the floor each one adds to: the same document parsed into the
// source type with no conversion (`[StreamString]`, `[Double]`). 2,000 values each, so the
// per-value work dominates the parse. ISO 8601 also runs against `Date.ISO8601FormatStyle` over
// the same strings, which is what a hand-written strategy would otherwise call.

@StreamParseable
struct FoundationDatesDocument {
  @StreamParseableMember(completedConversion: ISO8601Date.Array.self)
  var values: [Date] = []
}

@StreamParseable
struct FoundationMillisecondsDocument {
  @StreamParseableMember(completedConversion: UnixMillisecondsDate.Array.self)
  var values: [Date] = []
}

@StreamParseable
struct FoundationTextDocument {
  var values: [StreamString] = []
}

@StreamParseable
struct FoundationNumberDocument {
  var values: [Double] = []
}

@StreamParseable
struct FoundationURLDocument {
  var values: [URL] = []
}

@StreamParseable
struct FoundationUUIDDocument {
  var values: [UUID] = []
}

private enum FoundationPayloads {
  static let count = 2_000

  // Spread over 2000-2030 with a fraction on every third, the shapes APIs write.
  static let timestamps: [String] = (0..<count).map { index in
    let seconds: Int = 946_684_800 + (index &* 2_654_435_761) % 946_080_000
    let date = Date(timeIntervalSince1970: TimeInterval(seconds))
    let whole = date.formatted(.iso8601)
    guard index % 3 == 0 else { return whole }
    let fraction: String = ".\(index % 1000)Z"
    return String(whole.dropLast()) + fraction
  }
  static let milliseconds: [String] = (0..<count).map { index in
    let value: Int = 1_372_701_600_000 &+ index &* 86_400_013
    return String(value)
  }
  static let urls: [String] = (0..<count).map { index in
    "https://api.github.com/repos/owner\(index % 97)/project\(index)/commits/\(index &* 7919)"
  }
  static let uuids: [String] = (0..<count).map { index in
    var generator = SplitMix(seed: UInt64(index))
    var uuid: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    withUnsafeMutableBytes(of: &uuid) { raw in
      raw.storeBytes(of: generator.next(), toByteOffset: 0, as: UInt64.self)
      raw.storeBytes(of: generator.next(), toByteOffset: 8, as: UInt64.self)
    }
    return UUID(uuid: uuid).uuidString
  }

  static func quoted(_ values: [String]) -> [UInt8] {
    let elements: [String] = values.map { (value: String) -> String in "\"" + value + "\"" }
    return bare(elements)
  }
  static func bare(_ values: [String]) -> [UInt8] {
    let body: String = values.joined(separator: ",")
    let document: String = "{\"values\":[" + body + "]}"
    return Array(document.utf8)
  }
}

private struct SplitMix {
  var state: UInt64
  init(seed: UInt64) { self.state = seed }
  mutating func next() -> UInt64 {
    self.state &+= 0x9E37_79B9_7F4A_7C15
    var z = self.state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}

func foundationConversionBenchmarks() {
  let timestamps = FoundationPayloads.quoted(FoundationPayloads.timestamps)
  let milliseconds = FoundationPayloads.bare(FoundationPayloads.milliseconds)
  let urls = FoundationPayloads.quoted(FoundationPayloads.urls)
  let uuids = FoundationPayloads.quoted(FoundationPayloads.uuids)

  // Validated once at registration, outside every measured region.
  let dates: FoundationDatesDocument = expectParses {
    try timestamps.parse(FoundationDatesDocument.self, from: .json())
  }
  precondition(dates.values.count == FoundationPayloads.count)
  let style = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
  for (date, text) in zip(dates.values, FoundationPayloads.timestamps) where text.contains(".") {
    let foundation: Date = try! style.parse(text)
    let difference: Double = date.timeIntervalSince(foundation)
    precondition(abs(difference) < 1e-6)
  }
  let parsedUUIDs: FoundationUUIDDocument = expectParses {
    try uuids.parse(FoundationUUIDDocument.self, from: .json())
  }
  let uuidStrings: [String] = parsedUUIDs.values.map { (uuid: UUID) -> String in uuid.uuidString }
  precondition(uuidStrings == FoundationPayloads.uuids)
  let parsedURLs: FoundationURLDocument = expectParses {
    try urls.parse(FoundationURLDocument.self, from: .json())
  }
  let urlStrings: [String] = parsedURLs.values.map { (url: URL) -> String in url.absoluteString }
  precondition(urlStrings == FoundationPayloads.urls)
  let parsedMilliseconds: FoundationMillisecondsDocument = expectParses {
    try milliseconds.parse(FoundationMillisecondsDocument.self, from: .json())
  }
  precondition(parsedMilliseconds.values.count == FoundationPayloads.count)

  // To the partial, where every conversion here has already run: each value converts as it closes.
  // Stopping there keeps the model conversion's copy of the array out of the comparison.
  func row<Value: StreamParseable>(_ name: String, _ payload: [UInt8], _ type: Value.Type) {
    Benchmark("Foundation \(name)", configuration: payloadConfiguration) { benchmark in
      measurePayloadThroughput(benchmark, payload: payload) {
        blackHole(expectParses { try streamBulkDiscarding(payload, as: Value.self) })
      }
    }
  }

  row("2000 ISO 8601 - StreamString", timestamps, FoundationTextDocument.self)
  row("2000 ISO 8601 - ISO8601Date", timestamps, FoundationDatesDocument.self)
  // The same strings through Foundation's parser, after the same parse into `StreamString`.
  let plain = Date.ISO8601FormatStyle()
  Benchmark("Foundation 2000 ISO 8601 - ISO8601FormatStyle", configuration: payloadConfiguration) {
    benchmark in
    measurePayloadThroughput(benchmark, payload: timestamps) {
      let document: FoundationTextDocument.Partial = expectParses {
        try streamBulkDiscarding(timestamps, as: FoundationTextDocument.self)
      }
      blackHole(
        (document.values ?? []).map { (text: StreamString) -> Date in
          let string = String(text)
          return string.contains(".") ? try! style.parse(string) : try! plain.parse(string)
        }
      )
    }
  }

  row("2000 Unix ms - Double", milliseconds, FoundationNumberDocument.self)
  row("2000 Unix ms - UnixMillisecondsDate", milliseconds, FoundationMillisecondsDocument.self)
  row("2000 URLs - StreamString", urls, FoundationTextDocument.self)
  row("2000 URLs - URL", urls, FoundationURLDocument.self)
  row("2000 UUIDs - StreamString", uuids, FoundationTextDocument.self)
  row("2000 UUIDs - UUID", uuids, FoundationUUIDDocument.self)
}

// MARK: - GitHub events with Foundation members

// `BenchmarkGitHubEvent` with its timestamps as `Date` and its URLs as `URL`: 30 ISO 8601
// timestamps and 90 URLs (actor, avatar, repository) converted, plus each commit's URL. The
// `- bulk discarding` row of the String model is the floor.

// swiftlint:disable identifier_name
@StreamParseable
struct BenchmarkGitHubFoundationEvent {
  var type: String = ""
  @StreamParseableMember(completedConversion: ISO8601Date.self)
  var created_at: Date = .distantPast
  var actor: BenchmarkGitHubFoundationActor = BenchmarkGitHubFoundationActor()
  var repo: BenchmarkGitHubFoundationRepository = BenchmarkGitHubFoundationRepository()
  var payload: BenchmarkGitHubFoundationPayload = BenchmarkGitHubFoundationPayload()
  var id: String = ""
}

@StreamParseable
struct BenchmarkGitHubFoundationActor {
  var gravatar_id: String = ""
  var login: String = ""
  var avatar_url: URL? = nil
  var url: URL? = nil
  var id: Int = 0
}

@StreamParseable
struct BenchmarkGitHubFoundationRepository {
  var url: URL? = nil
  var id: Int = 0
  var name: String = ""
}

@StreamParseable
struct BenchmarkGitHubFoundationPayload {
  var commits: [BenchmarkGitHubFoundationCommit] = []
  var distinct_size: Int = 0
  var ref: String = ""
  var push_id: Int = 0
  var head: String = ""
  var before: String = ""
  var size: Int = 0
}

@StreamParseable
struct BenchmarkGitHubFoundationCommit {
  var url: URL? = nil
  var message: String = ""
  var distinct: Bool = false
  var sha: String = ""
  var author: BenchmarkGitHubCommitAuthor = BenchmarkGitHubCommitAuthor()
}
// swiftlint:enable identifier_name

func gitHubFoundationBenchmarks() {
  let payload = Payloads.githubEvents
  // Partials, as the String model's rows parse: most events have no `commits`, so the strict model
  // conversion would fail. The conversions still run, as each value closes.
  typealias Events = StreamArray<BenchmarkGitHubFoundationEvent.Partial>
  let events: Events = expectParses { try payload.parse(Events.self, from: .json()) }
  precondition(events.count == 30)
  let earliest = Date(timeIntervalSince1970: 1_357_000_000)
  let createdAt: Date = events[0].created_at?.value ?? .distantPast
  precondition(createdAt > earliest)
  let actorURL: String = String(describing: events[0].actor?.url)
  precondition(actorURL.contains("https://api.github.com/"))

  Benchmark("Real GitHub events Foundation - parse", configuration: payloadConfiguration) {
    benchmark in
    measurePayloadThroughput(benchmark, payload: payload) {
      blackHole(
        expectParses { try payload.parse(Events.self, from: .json()) }
      )
    }
  }
  typealias StringEvents = StreamArray<BenchmarkGitHubEvent.Partial>
  Benchmark("Real GitHub events Strings - parse", configuration: payloadConfiguration) {
    benchmark in
    measurePayloadThroughput(benchmark, payload: payload) {
      blackHole(expectParses { try payload.parse(StringEvents.self, from: .json()) })
    }
  }
}
