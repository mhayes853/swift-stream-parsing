import Foundation

// MARK: - Payloads

enum Payloads {
  static let flat = Array(
    """
    {"id":4,"name":"Blob Johnson","email":"blob@example.com","age":42,\
    "score":98.25,"isActive":true}
    """
    .utf8
  )

  static let nested = Array(
    """
    {"id":7,"name":"Blob Jr","company":{"name":"Point-Free",\
    "address":{"street":"123 Functional Way","city":"Brooklyn","postalCode":"11201"}}}
    """
    .utf8
  )

  static let userList = Array(Self.makeUserList(count: 100).utf8)
  static let userList10 = Array(Self.makeUserList(count: 10).utf8)
  static let userList400 = Array(Self.makeUserList(count: 400).utf8)

  static let matrix = Array(Self.makeMatrix(rows: 40, columns: 25).utf8)

  static let counts = Array(Self.makeCounts(count: 100).utf8)

  // Three container fields per element rather than per document, so container entry dominates.
  static let entryList = Array(Self.makeEntryList(count: 200).utf8)

  // Literals are at most 3.4% of a real document's bytes, so no corpus payload can resolve a change
  // to the literal path. This one is 62% literal bytes.
  static let literals = Array(Self.makeLiterals(count: 600).utf8)

  static let countsByKeyCount = Dictionary(
    uniqueKeysWithValues: Self.keyCounts.map { ($0, Array(Self.makeCounts(count: $0).utf8)) }
  )

  // Keys past fifteen bytes are heap allocated rather than inline, so materialising one costs a
  // malloc.
  static let countsLongKeys = Array(Self.makeCounts(count: 128, keyPrefix: Self.longKeyPrefix).utf8)

  // Isolates the allocation avoided when a resumed dictionary value is opened from its borrowed
  // span rather than from a newly materialised String.
  static let repeatedLongKeyDocument = Array(Self.makeRepeatedLongKeyDocument(count: 256).utf8)

  static let repeatedLongKey = "repeated_dictionary_key_with_a_much_longer_name_"

  static let keyCounts = [8, 32, 128, 512]

  static let shortKeyPrefix = "key_number_"
  static let longKeyPrefix = "key_number_with_a_much_longer_name_"

  static func countKeys(_ count: Int, prefix: String, from start: Int = 0) -> [[UInt8]] {
    (start..<(start + count)).map { Array("\(prefix)\($0)".utf8) }
  }

  // Names that differ from the first byte, which is what an object's keys look like and what a
  // leading word prefilter is good at.
  static func diverseKeys(_ count: Int, from start: Int) -> [[UInt8]] {
    (start..<(start + count))
      .map { index in
        let stem = Self.keyStems[index % Self.keyStems.count]
        return Array("\(stem)_\(index)".utf8)
      }
  }

  private static let keyStems = [
    "id", "name", "email", "created", "updated", "status", "count", "total", "user", "items",
    "price", "quantity", "label", "kind", "source", "target", "score", "rank", "tags", "owner",
    "body", "title", "url", "parent", "child", "depth"
  ]

  static let document = Array(Self.makeDocument(bodyLength: 8_000).utf8)

  // The string shapes that defeat the run scanner. The long string benchmark is one SIMD run, close
  // to a memcpy.

  // No run exceeds two bytes, so the per-escape state machine and scratch emission dominate.
  static let escapedString = Array(Self.makeEscapedDocument(repetitions: 1_300).utf8)

  // Half of the escapes are surrogate halves.
  static let unicodeEscapedString = Array(Self.makeUnicodeEscapedDocument(repetitions: 333).utf8)

  // Mixed two, three and four byte sequences, so the full UTF-8 validator runs on every chunk in
  // bulk and every character crosses the pending sequence path byte by byte.
  static let nonASCIIString = Array(Self.makeNonASCIIDocument(repetitions: 727).utf8)

  // Roughly a third of the payload is indentation.
  static let prettyUserList = Array(Self.makePrettyUserList(count: 100).utf8)

  // MARK: - Depth

  // The container bitmask caps depth at 64, and a frame is pushed and popped per level.
  static let deepObjects63 = Array(Self.makeDeepObjects(depth: 63).utf8)
  static let deepObjects16 = Array(Self.makeDeepObjects(depth: 16).utf8)
  static let deepArrays63 = Array(Self.makeDeepArrays(depth: 63).utf8)

  // MARK: - Schema width

  static let wideFirst = Array(Self.makeWideDocument(hitting: .first).utf8)
  static let wideLast = Array(Self.makeWideDocument(hitting: .last).utf8)
  static let wideMiss = Array(Self.makeWideDocument(hitting: .absent).utf8)

  // MARK: - Numbers in situ

  // 17-19 digit ids are what the eight-digit block was chosen for.
  static let largeIntegers = Array(
    Self.makeNumberArray(count: 2_000) { index in
      "\(1_000_000_000_000_000_000 &+ UInt64(index) &* 7_919)"
    }
    .utf8
  )

  static let floats = Array(
    Self.makeNumberArray(count: 2_000) { index in
      "\(index % 180 - 90).\(index % 1_000_000)e\(index % 17 - 8)"
    }
    .utf8
  )

  // Every Eisel-Lemire table row, which no corpus payload reaches outside -22 ... 22. The
  // significand shrinks near the upper limit to keep every number finite; the lower limit uses 19
  // digits so the smallest rows exercise subnormal rounding rather than collapsing to zero.
  static let wideExponentFloats = Array(
    Self.makeNumberArray(count: 6_510) { index in
      let exponent = -342 + index % 651
      let sign = index & 1 == 0 ? "" : "-"
      if exponent < -323 {
        return "\(sign)9876543210123456789e\(exponent)"
      }
      if exponent <= 289 {
        return "\(sign)1234567890123457e\(exponent)"
      }
      return "\(sign)1e\(exponent)"
    }
    .utf8
  )

  // MARK: - Real world

  static let twitter = Self.resource("twitter")

  // `canada` is float-heavy geometry, `citm_catalog` is deeply nested with heavily repeated keys,
  // `gsoc-2018` is large with long strings, `twitterescaped` is `twitter` with every non-ASCII
  // character written as a `\u` escape, and `github_events` is a small API response.
  static let canada = Self.resource("canada")
  static let citmCatalog = Self.resource("citm_catalog")
  static let gsoc2018 = Self.resource("gsoc-2018")
  static let githubEvents = Self.resource("github_events")
  static let twitterEscaped = Self.resource("twitterescaped")
  // `twitter` as Python's `json.dumps` writes it by default, so every whitespace run outside a
  // string is exactly one byte. Most tool-call output arrives this way, and neither the pretty
  // printed nor the minified corpora cover it.
  static let twitterSpaced = Self.resource("twitterspaced")

  // The only real payload whose numbers are mixed. 97.7% of `canada`'s tokens are one shape and 92%
  // of `citm_catalog`'s are a nine digit integer, so anything that dispatches on a number's shape
  // is predicted perfectly there and has to earn its keep here.
  static let mesh = Self.resource("mesh")

  // Dominated by long strings carrying `\n` and `\"` escapes, with tool-use objects between them.
  // The shape the convenience layer exists for, and the only payload both large and escape-heavy.
  static let llmMessage = Self.resource("llm_message")

  // The JSON inside Qwen 3's `<tool_call>` elements, whose control tokens are transport framing.
  // The search call is a small request and the workspace edit a medium one with escaped source
  // text; the third is direct structured output rather than a tool call.
  static let qwen3SearchToolCall = Array(Self.makeQwen3SearchToolCall().utf8)
  static let qwen3WorkspaceEditToolCall = Array(Self.makeQwen3WorkspaceEditToolCall().utf8)
  static let qwen3StructuredResponse = Array(Self.makeQwen3StructuredResponse().utf8)

  // Called once from the registration closure, where a note says why it is not optional.
  static func warmUp() {
    let all: [[UInt8]] = [
      Self.flat, Self.nested, Self.userList, Self.userList10, Self.userList400, Self.matrix,
      Self.counts, Self.entryList, Self.literals, Self.countsLongKeys,
      Self.repeatedLongKeyDocument, Self.document, Self.escapedString, Self.unicodeEscapedString,
      Self.nonASCIIString, Self.prettyUserList, Self.deepObjects63, Self.deepObjects16,
      Self.deepArrays63, Self.wideFirst, Self.wideLast, Self.wideMiss, Self.largeIntegers,
      Self.floats, Self.twitter, Self.canada, Self.citmCatalog, Self.gsoc2018, Self.githubEvents,
      Self.twitterEscaped, Self.llmMessage, Self.qwen3SearchToolCall,
      Self.qwen3WorkspaceEditToolCall, Self.qwen3StructuredResponse, Self.mesh
    ]
    var total = 0
    for payload in all { total &+= payload.count }
    for payload in Self.countsByKeyCount.values { total &+= payload.count }
    precondition(total > 0)
  }

  private static func resource(_ name: String) -> [UInt8] {
    guard
      let url = Bundle.module.url(
        forResource: name,
        withExtension: "json",
        subdirectory: "Resources"
      )
    else {
      preconditionFailure("\(name).json benchmark payload is missing")
    }
    guard let data = try? Data(contentsOf: url) else {
      preconditionFailure("\(name).json benchmark payload could not be loaded")
    }
    return Array(data)
  }

  private static func makeUserList(count: Int) -> String {
    let users = (0..<count)
      .map { index in
        """
        {"id":\(index),"name":"User Number \(index)","email":"user\(index)@example.com"}
        """
      }
      .joined(separator: ",")
    return "{\"users\":[\(users)],\"total\":\(count)}"
  }

  private static func makeMatrix(rows: Int, columns: Int) -> String {
    let rows = (0..<rows)
      .map { row in
        let values = (0..<columns).map { "\(row * columns + $0)" }.joined(separator: ",")
        return "[\(values)]"
      }
      .joined(separator: ",")
    return "{\"rows\":[\(rows)]}"
  }

  private static func makeEntryList(count: Int) -> String {
    let entries = (0..<count)
      .map { index in
        """
        {"id":\(index),"entities":{"hashtags":["tag\(index)","swift"],\
        "mentions":[\(index),\(index &+ 1)],"sizes":{"small":\(index),"large":\(index &* 2)}}}
        """
      }
      .joined(separator: ",")
    return "{\"entries\":[\(entries)]}"
  }

  private static func makeCounts(count: Int, keyPrefix: String = Payloads.shortKeyPrefix) -> String
  {
    let entries = (0..<count)
      .map { "\"\(keyPrefix)\($0)\":\($0)" }
      .joined(separator: ",")
    return "{\"counts\":{\(entries)}}"
  }

  private static func makeLiterals(count: Int) -> String {
    let values = ["true", "false", "null"]
    let entries = (0..<count)
      .map { "\"f\($0)\":\(values[$0 % values.count])" }
      .joined(separator: ",")
    return "{\(entries)}"
  }

  private static func makeRepeatedLongKeyDocument(count: Int) -> String {
    let entries = (0..<count)
      .map { "\"\(Self.repeatedLongKey)\":\($0)" }
      .joined(separator: ",")
    return "{\(entries)}"
  }

  private static func makeEscapedDocument(repetitions: Int) -> String {
    let body = String(repeating: #"a\nb\t"#, count: repetitions)
    return "{\"title\":\"Escapes\",\"body\":\"\(body)\"}"
  }

  private static func makeUnicodeEscapedDocument(repetitions: Int) -> String {
    let esc = "\u{5C}"
    let unit = "\(esc)u00e9\(esc)u20ac\(esc)ud83d\(esc)ude00"
    let body = String(repeating: unit, count: repetitions)
    return "{\"title\":\"Unicode escapes\",\"body\":\"\(body)\"}"
  }

  private static func makeNonASCIIDocument(repetitions: Int) -> String {
    let body = String(repeating: "éαあ😀", count: repetitions)
    return "{\"title\":\"Non-ASCII\",\"body\":\"\(body)\"}"
  }

  private static func makePrettyUserList(count: Int) -> String {
    let users = (0..<count)
      .map { index in
        """
              {
                "id": \(index),
                "name": "User Number \(index)",
                "email": "user\(index)@example.com"
              }
        """
      }
      .joined(separator: ",\n")
    return """
      {
        "users": [
      \(users)
        ],
        "total": \(count)
      }
      """
  }

  private static func makeDeepObjects(depth: Int) -> String {
    String(repeating: "{\"a\":", count: depth) + "1" + String(repeating: "}", count: depth)
  }

  private static func makeDeepArrays(depth: Int) -> String {
    String(repeating: "[", count: depth) + "1" + String(repeating: "]", count: depth)
  }

  enum WideHit {
    case first
    case last
    case absent
  }

  // Repeated so the scan is measured rather than the parse around it. Every entry hits the same
  // member, so a run reports one position on the curve instead of its average.
  private static func makeWideDocument(hitting hit: WideHit, count: Int = 256) -> String {
    let key =
      switch hit {
      case .first: Self.wideKeys.first!
      case .last: Self.wideKeys.last!
      case .absent: "not_a_declared_member"
      }
    let entries = (0..<count).map { "{\"\(key)\":\($0)}" }.joined(separator: ",")
    return "{\"rows\":[\(entries)]}"
  }

  // Must match `BenchmarkWide`'s members in declaration order.
  static let wideKeys = (0..<48).map { "field\($0)" }

  private static func makeNumberArray(count: Int, token: (Int) -> String) -> String {
    "{\"values\":[\((0..<count).map(token).joined(separator: ","))]}"
  }

  private static func makeDocument(bodyLength: Int) -> String {
    let word = "streaming "
    var body = ""
    body.reserveCapacity(bodyLength + word.count)
    while body.count < bodyLength {
      body += word
    }
    return "{\"title\":\"A Benchmark Document\",\"body\":\"\(body)\"}"
  }

  private static func makeQwen3SearchToolCall() -> String {
    let includes = [
      "Sources/**/*.swift", "Tests/**/*.swift", "Benchmarks/**/*.swift", "Package.swift",
      "*.md", "Sources/**/*.c", "Sources/**/*.h", "Plugins/**/*.swift", "Examples/**/*.swift",
      "Documentation/**/*.md", "Scripts/**/*.sh", ".github/**/*.yml"
    ]
    .map { "\"\($0)\"" }.joined(separator: ",")
    let excludes = [".build/**", ".git/**", "DerivedData/**", "*.generated.swift"]
      .map { "\"\($0)\"" }.joined(separator: ",")
    return """
      {"name":"search_code","arguments":{"query":"StreamParseableMember OR initialCapacity",\
      "path":"/workspace/swift-stream-parsing","include":[\(includes)],"exclude":[\(excludes)],\
      "case_sensitive":true,"max_results":200,"context":{"before":4,"after":8,\
      "languages":["swift","c","json","markdown"]},"edits":[]}}
      """
  }

  private static func makeQwen3WorkspaceEditToolCall() -> String {
    let edits = (0..<96)
      .map { index in
        let line = 18 + index * 7
        return """
          {"path":"Sources/Generated/Feature\(index).swift","line":\(line),"delete_count":2,\
          "replacement":"guard let value_\(index) else { return }\\nprocess(value_\(index), mode: \\\"streaming\\\")",\
          "reason":"Preserve incremental state while updating generated feature \(index)."}
          """
      }
      .joined(separator: ",")
    return """
      {"name":"apply_workspace_edits","arguments":{"query":"apply validated parser changes",\
      "path":"/workspace/swift-stream-parsing","include":["Sources/**/*.swift","Tests/**/*.swift"],\
      "exclude":[".build/**"],"case_sensitive":true,"max_results":96,"context":{"before":3,\
      "after":5,"languages":["swift"]},"edits":[\(edits)]}}
      """
  }

  private static func makeQwen3StructuredResponse() -> String {
    let findings = (0..<36)
      .map { index in
        let severity = ["info", "warning", "error"][index % 3]
        return """
          {"id":"finding-\(index)","severity":"\(severity)",\
          "path":"Sources/StreamParsingCore/Fast/Component\(index % 9).swift","line":\(31 + index * 11),\
          "title":"Incremental parser observation \(index)",\
          "detail":"Chunk boundary \(index) crosses a token; retain the pending bytes and resume without copying sealed storage.",\
          "tags":["streaming","performance","swift"]}
          """
      }
      .joined(separator: ",")
    return """
      {"summary":"The parser remains correct across the sampled chunk boundaries; the findings below identify optimization opportunities without changing observable values.",\
      "findings":[\(findings)],"recommendation":{"decision":"measure_before_merging",\
      "confidence":0.92,"steps":["run correctness tests","build release benchmarks",\
      "measure real payloads","inspect ARM assembly","compare retained snapshots"]}}
      """
  }
}
