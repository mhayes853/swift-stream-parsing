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

// `BenchmarkWide` is past `StreamFieldTable.indexThreshold`, so these keys go through the hash index.
// The first member, the last, and an undeclared key cover both ends of the table and the discard
// path.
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

  // The raw sink does no key matching, so the difference from the rows above is the schema's share.
  Benchmark("Schema 48 members - sink only") { benchmark in
    for _ in benchmark.scaledIterations {
      blackHole(expectParses { try runFastParser(Payloads.wideLast, chunk: .max) })
    }
  }
}

// MARK: - Buffer capacity

// A malloc guard on a capacity that is not the default: at the default the call is identical to a
// `Fast ...` row. The buffer holds the longest single token and a smaller one fails with
// `bufferExhausted`, so 64 B is the low end that still parses these payloads.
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

  // Long keys are the token that needs the room, so a capacity too small shows up here as a throw.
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

  // The parser's own buffer supplied by the caller. The control is `Fast Flat struct - bulk`, and
  // the difference is the malloc the allocating initializer pays per parser.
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

// The worst case of the resume path. Power-of-two chunks land inside a token only by accident; 3
// bytes cannot hold a four-byte UTF-8 sequence or a `\uXXXX` escape, and 7 and 13 are coprime with
// everything the generators emit, so the split walks through each token across the payload.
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

// `wide exponent floats` covers every Eisel-Lemire table row, because no real payload leaves
// -22 ... 22.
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

// `StreamSchema.enterField` runs once per container *occurrence*, so a model with its containers on
// the root hides its cost. `BenchmarkEntryList` enters container fields 600 times per document. The
// sink row has no schema at all, so the difference is what routing through one costs on this shape.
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

  // The macro cannot identify these container fields from syntax, so entry resolves through
  // `StreamContainerPartial`. Building a schema per container occurrence would show in the malloc
  // column against the row above.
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
