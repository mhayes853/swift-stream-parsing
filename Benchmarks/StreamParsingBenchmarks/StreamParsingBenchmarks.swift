import Benchmark
import Foundation
import StreamParsing
import StreamParsingCore

// MARK: - Benchmarks

let payloadMegabytesPerSecond = BenchmarkMetric.custom(
  "Payload MB/s",
  polarity: .prefersLarger,
  useScalingFactor: false
)

// Re-decoding every prefix can take more than a second per MB. The histogram records
// integers, so the streaming comparison needs a finer unit.
let payloadKilobytesPerSecond = BenchmarkMetric.custom(
  "Payload kB/s",
  polarity: .prefersLarger,
  useScalingFactor: false
)

let benchmarks: @Sendable () -> Void = {
  // Every payload is a `static let`, so an unloaded one initializes the first time a benchmark
  // reads it — inside a measured region, and for the corpus payloads that means `Bundle.module`
  // and `URL` resource loading counted against the first iteration's wall clock and mallocs.
  // Touching them here moves that to registration. It also stops the suite crashing: three runs
  // died in `NSURL` resource caching and in the runtime's conformance cache, each time in whatever
  // row happened to trip the lazy load, which reads as a parser crash and is not one.
  Payloads.warmUp()
  if ProcessInfo.processInfo.environment["STREAM_PARSING_COLLISION_REPORT"] == "1" {
    reportRealWorldDictionaryCollisions()
  }

  // Both hooks charge work to the code being measured. Keep them out of timing runs.
  var metrics: [BenchmarkMetric] = [.cpuTotal, .wallClock]
  #if AllocationCounts
  metrics.append(.mallocCountTotal)
  #endif
  if ProcessInfo.processInfo.environment["BENCH_ARC"] == "1" {
    metrics += [.retainCount, .releaseCount]
  }
  Benchmark.defaultConfiguration = Benchmark.Configuration(
    metrics: metrics,
    units: [payloadMegabytesPerSecond: .count, .mallocCountTotal: .count],
    warmupIterations: 3,
    maxDuration: .seconds(3)
  )

  Benchmark("Stream Flat struct - discarding") { benchmark in
    for _ in benchmark.scaledIterations {
      blackHole(try streamDiscarding(Payloads.flat, as: BenchmarkProfile.Partial.self))
    }
  }

  Benchmark("Stream Long string - discarding") { benchmark in
    for _ in benchmark.scaledIterations {
      blackHole(try streamDiscarding(Payloads.document, as: BenchmarkDocument.Partial.self))
    }
  }

  Benchmark("Stream Long string - snapshot per byte") { benchmark in
    for _ in benchmark.scaledIterations {
      blackHole(try streamSnapshotting(Payloads.document, as: BenchmarkDocument.Partial.self))
    }
  }

  Benchmark("Stream Array of structs - snapshot per byte") { benchmark in
    for _ in benchmark.scaledIterations {
      blackHole(try streamSnapshotting(Payloads.userList, as: BenchmarkUserList.Partial.self))
    }
  }

  Benchmark("Stream Array of structs - discarding") { benchmark in
    for _ in benchmark.scaledIterations {
      blackHole(try streamDiscarding(Payloads.userList, as: BenchmarkUserList.Partial.self))
    }
  }

  Benchmark("Stream Array of structs - bulk discarding") { benchmark in
    for _ in benchmark.scaledIterations {
      blackHole(try streamBulkDiscarding(Payloads.userList, as: BenchmarkUserList.Partial.self))
    }
  }

  for chunk in [16, 64, 256] {
    Benchmark("Stream Array of structs - snapshot per \(chunk)B chunk") { benchmark in
      for _ in benchmark.scaledIterations {
        blackHole(
          try streamSnapshottingChunks(
            Payloads.userList,
            chunk: chunk,
            as: BenchmarkUserList.Partial.self
          )
        )
      }
    }

    Benchmark("Stream Array of structs - view read per \(chunk)B chunk") { benchmark in
      for _ in benchmark.scaledIterations {
        blackHole(
          try streamViewingChunks(
            Payloads.userList,
            chunk: chunk,
            as: BenchmarkUserList.Partial.self
          ) { blackHole($0.total?.value) }
        )
      }
    }
  }

  Benchmark("Stream Array of structs - view read per byte") { benchmark in
    for _ in benchmark.scaledIterations {
      var stream = PartialsStream(
        initialValue: BenchmarkUserList.Partial(),
        from: .json()
      )
      for byte in Payloads.userList {
        try stream.next(byte)
        stream.withView { blackHole($0.total?.value) }
      }
      blackHole(try stream.finishPartial())
    }
  }

  // The `Scaling` axis is user count and nothing else. 100 users is the payload every
  // `Stream Array of structs` row above uses, so its two scaling rows were literal duplicates of
  // them and are gone; these are the other two points.
  for (name, payload) in [
    ("10 users", Payloads.userList10),
    ("400 users", Payloads.userList400)
  ] {
    Benchmark("Scaling \(name) - discarding") { benchmark in
      for _ in benchmark.scaledIterations {
        blackHole(try streamDiscarding(payload, as: BenchmarkUserList.Partial.self))
      }
    }

    Benchmark("Scaling \(name) - snapshot per byte") { benchmark in
      for _ in benchmark.scaledIterations {
        blackHole(try streamSnapshotting(payload, as: BenchmarkUserList.Partial.self))
      }
    }
  }

  addFastParserBenchmarks()
  layerOverheadBenchmarks()
  typedShapeBenchmarks()
  enumBenchmarks()
  parserShapeBenchmarks()
  separatorShapeBenchmarks()
  realWorldBenchmarks()
  endToEndDecodingBenchmarks()
  endToEndStreamingBenchmarks()
  streamingAPIBenchmarks()
  retentionBenchmarks()
  dictionaryAllocationBenchmarks()
  homogeneousLeafBenchmarks()
  if #available(macOS 26.0, *) {
    inlineArrayBenchmarks()
  }
  stringValueBenchmarks()
  base64Benchmarks()
  foundationConversionBenchmarks()
  gitHubFoundationBenchmarks()
  modelConversionBenchmarks()
  keyLookupBenchmarks()
  crossModuleBenchmarks()
  genericBenchmarks()
  setupBenchmarks()
}

// MARK: - Helpers

// A `try?` in a benchmark closure scores an aborted parse as fast, so failures trap instead.
func expectParses<Value>(_ work: () throws -> Value) -> Value {
  do {
    return try work()
  } catch {
    preconditionFailure("Benchmark payload failed to parse: \(error)")
  }
}

/// Returns the nanoseconds the measured iterations took.
@discardableResult
func measurePayloadThroughput(
  _ benchmark: Benchmark,
  payload: [UInt8],
  inKilobytes: Bool = false,
  work: () -> Void
) -> UInt64 {
  let start = DispatchTime.now().uptimeNanoseconds
  for _ in benchmark.scaledIterations {
    work()
  }
  let elapsed = DispatchTime.now().uptimeNanoseconds - start
  let bytes = Double(payload.count * benchmark.scaledIterations.count)
  let megabytesPerSecond = bytes / Double(elapsed) * 1_000_000_000 / 1_000_000
  if inKilobytes {
    benchmark.measurement(payloadKilobytesPerSecond, Int(megabytesPerSecond * 1_000))
  } else {
    benchmark.measurement(payloadMegabytesPerSecond, Int(megabytesPerSecond))
  }
  return elapsed
}

func streamDiscarding<Value: StreamParseable>(
  _ bytes: [UInt8],
  as type: Value.Type,
  format: JSONStreamFormat = .json()
) throws -> Value.Partial {
  var stream = PartialsStream<Value>(from: format)
  for byte in bytes {
    try stream.next(byte)
  }
  return try stream.finishPartial()
}

func streamDiscardingChunks<Value: StreamParseable>(
  _ bytes: [UInt8],
  chunk: Int,
  as type: Value.Type,
  format: JSONStreamFormat = .json()
) throws -> Value.Partial {
  var stream = PartialsStream<Value>(from: format)
  var index = bytes.startIndex
  while index < bytes.endIndex {
    let end = bytes.index(index, offsetBy: chunk, limitedBy: bytes.endIndex) ?? bytes.endIndex
    try stream.next(bytes[index..<end])
    index = end
  }
  return try stream.finishPartial()
}

func streamSnapshotting<Value: StreamParseable>(
  _ bytes: [UInt8],
  as type: Value.Type
) throws -> Value.Partial {
  var stream = PartialsStream<Value>(from: .json())
  for byte in bytes {
    try stream.next(byte)
    blackHole(stream.current)
  }
  return try stream.finishPartial()
}

func streamSnapshottingChunks<Value: StreamParseable>(
  _ bytes: [UInt8],
  chunk: Int,
  as type: Value.Type
) throws -> Value.Partial {
  var stream = PartialsStream<Value>(from: .json())
  var index = bytes.startIndex
  while index < bytes.endIndex {
    let end = bytes.index(index, offsetBy: chunk, limitedBy: bytes.endIndex) ?? bytes.endIndex
    try stream.next(bytes[index..<end])
    blackHole(stream.current)
    index = end
  }
  return try stream.finishPartial()
}

func streamViewingChunks<Value: StreamParseable>(
  _ bytes: [UInt8],
  chunk: Int,
  as type: Value.Type,
  read: (borrowing Value.Partial.View) -> Void
) throws -> Value.Partial {
  var stream = PartialsStream<Value>(from: .json())
  var index = bytes.startIndex
  while index < bytes.endIndex {
    let end = bytes.index(index, offsetBy: chunk, limitedBy: bytes.endIndex) ?? bytes.endIndex
    try stream.next(bytes[index..<end])
    stream.withView { read($0) }
    index = end
  }
  return try stream.finishPartial()
}

func streamBulkDiscarding<Value: StreamParseable>(
  _ bytes: [UInt8],
  as type: Value.Type,
  format: JSONStreamFormat = .json()
) throws -> Value.Partial {
  var stream = PartialsStream<Value>(from: format)
  try stream.next(bytes)
  return try stream.finishPartial()
}
