import Benchmark
import StreamParsing

// `PartialsStream.init` reads `Value.streamSchema` once, which the real-world rows bury under
// kilobytes of parsing. `StreamArray<Int>` is read through the schema cache, so its row is the
// control for the others.
private let emptyObject = Array("{}".utf8)

func setupBenchmarks() {
  Benchmark("Setup Flat struct - schema read") { benchmark in
    for _ in benchmark.scaledIterations {
      blackHole(BenchmarkProfile.Partial.streamSchema)
    }
  }

  Benchmark("Setup StreamArray<Int> - schema read") { benchmark in
    for _ in benchmark.scaledIterations {
      blackHole(StreamArray<Int>.streamSchema)
    }
  }

  Benchmark("Setup Flat struct - empty object stream") { benchmark in
    for _ in benchmark.scaledIterations {
      blackHole(
        expectParses {
          // Made in the closure: a closure cannot consume a stream it captures.
          var stream = PartialsStream(initialValue: BenchmarkProfile.Partial(), from: .json())
          try stream.next(emptyObject)
          return try stream.finishPartial()
        }
      )
    }
  }
}
