import Benchmark
import StreamParsing
import StreamParsingCore

// MARK: - Depth

// Read the per-level cost, not throughput: these payloads are so small that throughput is noise.
private func depthBenchmarks() {
  let payloads: [(String, [UInt8])] = [
    ("objects 16", Payloads.deepObjects16),
    ("objects 63", Payloads.deepObjects63),
    ("arrays 63", Payloads.deepArrays63),
  ]

  for (name, payload) in payloads {
    Benchmark("Depth \(name) - bulk") { benchmark in
      for _ in benchmark.scaledIterations {
        blackHole(expectParses { try runFastParser(payload, chunk: .max) })
      }
    }

    Benchmark("Depth \(name) - byte by byte") { benchmark in
      for _ in benchmark.scaledIterations {
        blackHole(expectParses { try runFastParserByteAtATime(payload) })
      }
    }
  }
}

// MARK: - Schema width

private func schemaWidthBenchmarks() {
  let cases: [(String, [UInt8])] = [
    ("first member", Payloads.wideFirst),
    ("last member", Payloads.wideLast),
    ("undeclared key", Payloads.wideMiss),
  ]

  for (name, payload) in cases {
    Benchmark("Schema 48 members - \(name)") { benchmark in
      for _ in benchmark.scaledIterations {
        blackHole(expectParses { try streamBulkDiscarding(payload, as: BenchmarkWideRows.Partial.self) })
      }
    }
  }

  Benchmark("Schema 48 members - sink only") { benchmark in
    for _ in benchmark.scaledIterations {
      blackHole(expectParses { try runFastParser(Payloads.wideLast, chunk: .max) })
    }
  }
}

// MARK: - Buffer capacity

// 64 B is the smallest capacity that holds the longest token without `bufferExhausted`.
private func bufferCapacityBenchmarks() {
  let configuration = Benchmark.defaultConfiguration

  for capacity in [64] {
    Benchmark("Buffer \(capacity)B - array of structs", configuration: configuration) { benchmark in
      for _ in benchmark.scaledIterations {
        blackHole(
          expectParses {
            try runFastParser(Payloads.userList, chunk: 64, bufferCapacity: capacity)
          }
        )
      }
    }
  }

  for capacity in [64, 4_096] {
    Benchmark("Buffer \(capacity)B - long keys", configuration: configuration) { benchmark in
      for _ in benchmark.scaledIterations {
        blackHole(
          expectParses {
            try runFastParser(Payloads.countsLongKeys, chunk: 64, bufferCapacity: capacity)
          }
        )
      }
    }
  }

  // Caller-supplied buffer; diff vs `Fast Flat struct - bulk` isolates the parser's malloc.
  Benchmark("Buffer supplied - flat struct", configuration: configuration) { benchmark in
    for _ in benchmark.scaledIterations {
      blackHole(
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 256) { buffer in
          expectParses {
            var parser = JSONParser(buffer: buffer)
            var sink = FastCountingSink()
            try Payloads.flat.withUnsafeBufferPointer { try parser.parse($0, into: &sink) }
            try parser.finish(into: &sink)
            return sink.checksum
          }
        }
      )
    }
  }
}

// MARK: - Chunk boundaries

// 3 B splits every 4-byte UTF-8 scalar and `\uXXXX` escape; 7 and 13 are coprime with generator widths.
private func chunkBoundaryBenchmarks() {
  let payloads: [(String, [UInt8])] = [
    ("escaped string", Payloads.escapedString),
    ("unicode escaped", Payloads.unicodeEscapedString),
    ("non-ASCII", Payloads.nonASCIIString),
    ("array of structs", Payloads.userList),
    ("large integers", Payloads.largeIntegers),
  ]

  for (name, payload) in payloads {
    for chunk in [3, 7, 13] {
      Benchmark("Boundary \(name) - \(chunk)B chunks", configuration: payloadConfiguration) { benchmark in
        measurePayloadThroughput(benchmark, payload: payload) {
          blackHole(expectParses { try runFastParser(payload, chunk: chunk) })
        }
      }
    }
  }
}

// MARK: - Numbers in situ

private func numberBenchmarks() {
  let payloads: [(String, [UInt8])] = [
    ("large integers", Payloads.largeIntegers),
    ("floats", Payloads.floats),
    ("wide exponent floats", Payloads.wideExponentFloats),
    ("small integers", Payloads.matrix),
  ]

  for (name, payload) in payloads {
    Benchmark("Numbers \(name) - bulk", configuration: payloadConfiguration) { benchmark in
      measurePayloadThroughput(benchmark, payload: payload) {
        blackHole(expectParses { try runFastParser(payload, chunk: .max) })
      }
    }

    Benchmark("Numbers \(name) - byte by byte", configuration: payloadConfiguration) { benchmark in
      measurePayloadThroughput(benchmark, payload: payload) {
        blackHole(expectParses { try runFastParserByteAtATime(payload) })
      }
    }
  }

  Benchmark("Numbers large integers - discarding") { benchmark in
    for _ in benchmark.scaledIterations {
      blackHole(
        expectParses {
          try streamBulkDiscarding(Payloads.largeIntegers, as: BenchmarkIntegers.Partial.self)
        }
      )
    }
  }

  Benchmark("Numbers floats - discarding") { benchmark in
    for _ in benchmark.scaledIterations {
      blackHole(
        expectParses { try streamBulkDiscarding(Payloads.floats, as: BenchmarkFloats.Partial.self) }
      )
    }
  }

  Benchmark("Numbers wide exponent floats - discarding") { benchmark in
    for _ in benchmark.scaledIterations {
      blackHole(
        expectParses {
          try streamBulkDiscarding(
            Payloads.wideExponentFloats, as: BenchmarkFloats.Partial.self
          )
        }
      )
    }
  }
}

// MARK: - Container field entry

private func containerFieldBenchmarks() {
  Benchmark("Fields per element - bulk discarding", configuration: payloadConfiguration) { benchmark in
    measurePayloadThroughput(benchmark, payload: Payloads.entryList) {
      blackHole(
        expectParses {
          try streamBulkDiscarding(Payloads.entryList, as: BenchmarkEntryList.Partial.self)
        }
      )
    }
  }

  Benchmark("Fields per element - sink only", configuration: payloadConfiguration) { benchmark in
    measurePayloadThroughput(benchmark, payload: Payloads.entryList) {
      blackHole(expectParses { try runFastParser(Payloads.entryList, chunk: .max) })
    }
  }

  Benchmark(
    "Fields per element - bulk discarding, aliased",
    configuration: payloadConfiguration
  ) { benchmark in
    measurePayloadThroughput(benchmark, payload: Payloads.entryList) {
      blackHole(
        expectParses {
          try streamBulkDiscarding(Payloads.entryList, as: BenchmarkAliasedEntryList.Partial.self)
        }
      )
    }
  }
}

func parserShapeBenchmarks() {
  depthBenchmarks()
  schemaWidthBenchmarks()
  containerFieldBenchmarks()
  bufferCapacityBenchmarks()
  chunkBoundaryBenchmarks()
  numberBenchmarks()
}
