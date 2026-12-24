import Foundation

// Builds `Web/generated/` from the two places evidence is actually written: `PROGRESSION.md`
// and the source comments. Run through `./Web/generate`.

func fail(_ message: String) -> Never {
  FileHandle.standardError.write(Data("error: \(message)\n".utf8))
  exit(1)
}

let arguments = CommandLine.arguments
let rawRoot = arguments.count > 1 ? arguments[1] : FileManager.default.currentDirectoryPath
let root = URL(fileURLWithPath: rawRoot).standardizedFileURL.path
let only = arguments.count > 2 ? arguments[2] : "all"
guard ["all", "content", "traces"].contains(only) else {
  fail("unknown mode '\(only)'; expected all, content, or traces")
}

func path(_ components: String...) -> String { ([root] + components).joined(separator: "/") }

let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
let timestamp = ISO8601DateFormatter().string(from: Date())

try FileManager.default.createDirectory(
  atPath: path("Web", "generated"), withIntermediateDirectories: true)

// MARK: - Content

if only == "all" || only == "content" {
  let docPath = path("PROGRESSION.md")
  guard let docText = try? String(contentsOfFile: docPath, encoding: .utf8) else {
    fail("cannot read \(docPath)")
  }
  var (doc, docWarnings) = DocumentExtractor(path: "PROGRESSION.md", text: docText).extract()

  // Dates come from the document's own history rather than from anything written in it, so an
  // experiment is dated by the commit that recorded it and nobody has to maintain a date line.
  let history = HistoryExtractor(
    root: root, file: "PROGRESSION.md", formerNames: ["NEW_ARCHITECTURE.md"]).extract()
  docWarnings += history.warnings
  for index in doc.sections.indices {
    doc.sections[index].history = history.history[doc.sections[index].path]
  }
  let dated = doc.sections.filter { $0.history != nil }.count
  if dated < doc.sections.count && !history.history.isEmpty {
    // Named, so the warning says which heading to look at rather than only that one exists.
    let undated = doc.sections.filter { $0.history == nil }.map(\.path)
    docWarnings.append(
      "\(undated.count) section(s) carry no date: \(undated.joined(separator: ", "))")
  }

  // The macro targets are indexed with the library: the Macros view's chart cites the generator
  // the way a parse path node cites a kernel, and the downstream example is the proof a macro
  // outside the package can use it.
  let swift = try SourceExtractor(roots: [
    path("Sources", "StreamParsingCore"), path("Sources", "StreamParsing"),
    path("Sources", "StreamParsingMacroSupport"), path("Sources", "StreamParsingMacros"),
    path("Sources", "StreamParsingKeyDecoding"),
    path("SmokeTests", "MacroSupport", "Sources", "SupportMacros")
  ]).extract()

  var sources = swift.decls
  // The header holds the inline kernels; the `.c` files the out-of-line ones, whose
  // comments carry their measurements. Same shape, same extractor.
  let cFiles = [
    path("Sources", "StreamParsingShims", "include", "StreamParsingShims.h"),
    path("Sources", "StreamParsingShims", "Unescape.c"),
    path("Sources", "StreamParsingShims", "AVX2.c"),
    path("Sources", "StreamParsingShims", "UTF8.h")
  ]
  for file in cFiles {
    sources.merge(try CHeaderExtractor(path: file).extract(), uniquingKeysWith: +)
  }

  // Paths are stored relative to the repository root so the bundle does not embed a machine's
  // checkout location and stays byte-identical across worktrees.
  let rootPrefix = root + "/"
  for (key, declarations) in sources {
    sources[key] = declarations.map { decl in
      var copy = decl
      if copy.file.hasPrefix(rootPrefix) { copy.file.removeFirst(rootPrefix.count) }
      return copy
    }
  }

  let verdictCounts = Dictionary(grouping: doc.sections, by: \.verdict).mapValues(\.count)

  let bundle = ContentBundle(
    generatedAt: timestamp, doc: doc, sources: sources,
    stats: ContentBundle.Stats(
      sectionCount: doc.sections.count, tableCount: doc.sections.reduce(0) { $0 + $1.tables.count },
      codeBlockCount: doc.sections.reduce(0) { $0 + $1.codeBlocks.count },
      declCount: sources.values.reduce(0) { $0 + $1.count }, fileCount: swift.fileCount + cFiles.count,
      verdictCounts: verdictCounts, datedSections: dated,
      firstRecorded: doc.sections.compactMap(\.history?.recorded).min(),
      lastRecorded: doc.sections.compactMap(\.history?.revised).max()))

  // Reference validation, before anything is written: a dangling slug or a renamed symbol is a
  // build failure, not a broken link discovered in the browser.
  let pipelinePath = path("Web", "content", "pipeline.json")
  if let data = FileManager.default.contents(atPath: pipelinePath) {
    let pipeline: Pipeline
    do { pipeline = try JSONDecoder().decode(Pipeline.self, from: data) } catch {
      fail("pipeline.json is not valid: \(error)")
    }
    let asmSymbols = Set(
      ((try? FileManager.default.contentsOfDirectory(atPath: path("Web", "generated", "asm"))) ?? [])
        .filter { $0.hasSuffix(".txt") }.map { String($0.dropLast(4)) })
    let report = ReferenceReport.validate(
      pipeline, sections: doc.sections, sources: sources, asmSymbols: asmSymbols)
    for warning in docWarnings + report.warnings { print("warning: \(warning)") }
    if !report.errors.isEmpty {
      for e in report.errors { FileHandle.standardError.write(Data("error: \(e)\n".utf8)) }
      fail("\(report.errors.count) dangling reference(s) in pipeline.json")
    }
    let stepCount = pipeline.nodes.reduce(0) { $0 + $1.steps.count }
    print(
      "pipeline: \(pipeline.nodes.count) nodes across \(pipeline.stages.count) stages, all references resolve"
    )
    print(
      "steps: \(stepCount) algorithm steps across \(pipeline.nodes.count) charts, every graph reachable and terminating"
    )
    print(
      "overview: \(pipeline.overview.how.count) how, \(pipeline.overview.why.count) why, all citations resolve"
    )
  } else {
    for warning in docWarnings { print("warning: \(warning)") }
    print("note: no pipeline.json yet; skipping reference validation")
  }

  // MARK: Library

  // The Tests and Macros views. Validated against the same source index and node list as the
  // pipeline, so a renamed generator function or a deleted node breaks these citations too.
  let library = try TestExtractor(root: root).extract()
  var guides: [String: DocBundle] = [:]
  for (id, file) in [
    ("macro-support", "Sources/StreamParsingMacroSupport/Documentation.docc/StreamParsingMacroSupport.md"),
    ("readme", "README.md")
  ] {
    guard let text = try? String(contentsOfFile: path(file), encoding: .utf8) else {
      fail("cannot read \(file)")
    }
    guides[id] = DocumentExtractor(path: file, text: text).extract().0
  }
  func decodeContent<T: Decodable>(_ name: String, as type: T.Type) -> T {
    let file = path("Web", "content", name)
    guard let data = FileManager.default.contents(atPath: file) else { fail("cannot read \(file)") }
    do { return try JSONDecoder().decode(T.self, from: data) } catch {
      fail("\(name) is not valid: \(error)")
    }
  }
  let testsContent = decodeContent("tests.json", as: TestsContent.self)
  let macrosContent = decodeContent("macros.json", as: MacrosContent.self)
  let pipelineNodeIDs = Set(
    decodeContent("pipeline.json", as: Pipeline.self).nodes.map(\.id))
  let libraryReport = ReferenceReport.validateLibrary(
    tests: testsContent, macros: macrosContent, library: library.decls,
    snapshots: library.snapshots, guides: guides, sources: sources, nodeIDs: pipelineNodeIDs)
  for warning in libraryReport.warnings { print("warning: \(warning)") }
  if !libraryReport.errors.isEmpty {
    for e in libraryReport.errors { FileHandle.standardError.write(Data("error: \(e)\n".utf8)) }
    fail("\(libraryReport.errors.count) dangling reference(s) in tests.json / macros.json")
  }
  let cited = ReferenceReport.libraryCitations(tests: testsContent, macros: macrosContent)
  let libraryBundle = LibraryBundle(
    generatedAt: timestamp, tests: library.index,
    decls: Dictionary(uniqueKeysWithValues: cited.compactMap { key in
      library.decls[key]?.first.map { (key, $0) }
    }),
    snapshots: library.snapshots.filter { entry in
      cited.contains(entry.key) || macrosContent.examples.contains { $0.test == entry.key }
    }, guides: guides)
  try encoder.encode(libraryBundle).write(
    to: URL(fileURLWithPath: path("Web", "generated", "library.json")))
  let testCount = library.index.targets.reduce(0) { $0 + $1.tests }
  print(
    """
    library.json: \(testCount) tests across \(library.index.targets.count) targets, \
    \(testsContent.guarantees.count) guarantees citing \(cited.count) declarations, \
    \(libraryBundle.snapshots.count) macro expansions, \(macrosContent.chart.steps.count) chart steps
    """)

  // Split on write. The declaration bodies are ~80% of the bytes and are only needed once a
  // detail panel's Source tab is opened, so the walkthrough does not wait on them.
  try encoder.encode(SourceBundle(generatedAt: timestamp, sources: bundle.sources)).write(
    to: URL(fileURLWithPath: path("Web", "generated", "sources.json")))
  var docOnly = bundle
  docOnly.sources = [:]
  try encoder.encode(docOnly).write(
    to: URL(fileURLWithPath: path("Web", "generated", "content.json")))
  print(
    """
    content.json: \(bundle.stats.sectionCount) sections, \(bundle.stats.tableCount) tables, \
    \(bundle.stats.declCount) declarations from \(bundle.stats.fileCount) files
      verdicts: \(verdictCounts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
      dated: \(dated)/\(doc.sections.count) sections over \(history.revisions.count) revisions of the log, \
    \((bundle.stats.firstRecorded ?? "?").prefix(10)) to \((bundle.stats.lastRecorded ?? "?").prefix(10))
    """)
}

// MARK: - Traces

if only == "all" || only == "traces" {
  #if arch(arm64)
    let arch = "arm64"
  #elseif arch(x86_64)
    let arch = "x86_64"
  #else
    let arch = "portable"
  #endif

  // The sink boundary onwards. Built ahead of the bundle because the skip walk takes its subtree
  // from the disposition run rather than being told where it is, and because a single literal of
  // this many recorders is more than the type checker will sit through.
  let dispositions = try SinkTraces.dispositions(
    sample: #"{"id":7,"name":"Ada","extra":[12345,-6.5e2,{"k":"a\"b"}],"score":1.5}"#,
    skipping: "extra")
  let skipRun = try SinkTraces.skipRun(for: dispositions)
  let (frames, views) = try RoutingTraces.frames(
    sample:
      #"{"id":7,"active":true,"name":"Ada","address":{"city":"Cairo","zip":11511},"score":1.5}"#)
  // Chunk sizes chosen to cross each boundary once: the inline buffer, then the first sealed
  // block, then the doubled one. What the boundaries *are* comes off the type.
  let filler = "streaming bytes arrive a chunk at a time, and the string grows to hold them; "
  let streamString = StorageTraces.streamString(
    chunks: [24, 24, 24, 200, 300, 400, 500, 200].map { count in
      String(String(repeating: filler, count: count / filler.count + 1).prefix(count))
    })
  let collections = StorageTraces.collections(
    elements: 36,
    keys: [
      "id", "text", "user", "lang", "source", "truncated", "favorited", "retweeted", "entities",
      "metadata"
    ])

  let traces = TraceBundle(
    generatedAt: timestamp, arch: arch,
    // Long enough to fill two vector blocks before the escape, so the animation shows a clean
    // block, then the block that terminates.
    stringRun: KernelTraces.stringRun(sample: #"a streaming JSON value with an \"escape\" in it"#),
    whitespace: KernelTraces.whitespace(
      sample: """
        {
          "id": 4,
          "tags": [1, 2],
          "compact":{"a":1}
        }
        """),
    containers: try ParserTraces.containers(
      sample: #"{"id":4,"tags":["a",{"k":[true]}],"ok":null}"#),
    structuralBlocks: try BlockTraces.structural(),
    number: KernelTraces.numbers(["582", "12345678", "7", "-3.1415", "1e10", "99999999999"]),
    whitespaceTable: KernelTraces.whitespaceTable(), numberTable: KernelTraces.numberTable(),
    // Two, three and four byte sequences in one block, so all three lookups have something to say
    // and the must-continue fact fires where no pair of adjacent bytes could see it.
    utf8: KernelTraces.utf8(sample: "aé\u{20AC}b\u{1F600}cd"), escapes: KernelTraces.escapes(),
    // A document with a container, both string forms, both literals and a number, so the call log
    // shows every group the protocol declares.
    sinkCalls: try SinkTraces.sinkCalls(
      sample: #"{"id":7,"tag":"a\"b","ok":true,"none":null,"xs":[1,2]}"#),
    dispositions: dispositions, skipRun: skipRun, skipBlocks: try BlockTraces.skip(),
    fieldMatch: RoutingTraces.fieldMatch(),
    frames: frames, streamString: streamString, collections: collections, views: views,
    // Under 64 bytes so no chunk reaches the block walk, and holding each token that behaves
    // differently when cut: a key, a string with an escape, a number, a literal and a nested array.
    chunkCuts: try TestTraces.chunkCuts(
      sample: #"{"id":42,"name":"Ad\u00e9","tags":["x"],"ok":true,"n":-1.5}"#))

  let out = path("Web", "generated", "traces.json")
  try encoder.encode(traces).write(to: URL(fileURLWithPath: out))

  let unverified =
    [
      traces.stringRun.verified, traces.whitespaceTable.verified, traces.numberTable.verified,
      traces.utf8.verified, traces.escapes.verified, traces.containers.offsetsVerified,
      traces.structuralBlocks.verified,
      traces.sinkCalls.verified, traces.dispositions.verified, traces.skipRun.verified,
      traces.skipBlocks.verified,
      traces.fieldMatch.verified, traces.frames.verified, traces.streamString.verified,
      traces.collections.verified, traces.views.verified, traces.chunkCuts.verified
    ].filter { !$0 }.count + traces.number.cases.filter { !$0.verified }.count
  print(
    """
    traces.json: \(arch); stringRun \(traces.stringRun.blocks.count) blocks, \
    whitespace \(traces.whitespace.calls.count) calls, \
    containers \(traces.containers.steps.count) steps (depth ceiling \(traces.containers.maximumDepth)), \
    structural blocks \(traces.structuralBlocks.cases.reduce(0) { $0 + $1.blocks.count }) across \
    \(traces.structuralBlocks.cases.count) cases, \
    numbers \(traces.number.cases.count) cases, \
    tables \(traces.whitespaceTable.tables.count + traces.numberTable.tables.count + traces.utf8.tables.count) \
    across whitespace/number/UTF-8, escapes \(traces.escapes.entries.count) entries
    """)
  print(
    """
    sink boundary: \(traces.sinkCalls.calls.count) sink calls, \
    dispositions \(traces.dispositions.streamed.count) streamed vs \(traces.dispositions.skipped.count) skipped, \
    skip walk \(traces.skipRun.steps.count) steps, \
    skip blocks \(traces.skipBlocks.blocks.count), \
    field match \(traces.fieldMatch.tables.count) tables \
    (\(traces.fieldMatch.tables.map { "\($0.entries.count) \($0.strategy)" }.joined(separator: ", "))), \
    frames \(traces.frames.steps.count) steps over \(traces.frames.schemas.count) schemas, \
    StreamString \(traces.streamString.steps.count) appends to \(traces.streamString.steps.last?.utf8Count ?? 0) bytes, \
    collections \(traces.collections.array.steps.count) array steps and \(traces.collections.dictionary.steps.count) keys
    """)
  if unverified > 0 {
    fail("\(unverified) trace(s) disagree with the shipped kernel — a mirror has drifted")
  }
  print("traces: every mirrored kernel agrees with the shipped function")
}
