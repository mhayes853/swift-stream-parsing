import Benchmark
import StreamParsing
import StreamParsingBenchmarkModels
import StreamParsingCore

// Mirrors in-module rows over public copies to price the module boundary; registered last to keep batch positions.

func crossModuleBenchmarks() {
  Benchmark("Stream Flat struct - discarding cross-module") { benchmark in
    for _ in benchmark.scaledIterations {
      blackHole(try streamDiscarding(Payloads.flat, as: CrossModuleProfile.Partial.self))
    }
  }

  let twitterFull = expectParses {
    try streamBulkDiscarding(Payloads.twitter, as: CrossModuleTwitterFull.Partial.self)
  }
  precondition(twitterFull.statuses?.count == 100)
  precondition(twitterFull.statuses?[0].user?.screen_name == "ayuu0123")
  addCrossModuleBulkDiscardingRow(
    "Twitter full",
    payload: Payloads.twitter,
    as: CrossModuleTwitterFull.Partial.self
  )
}

private func addCrossModuleBulkDiscardingRow<Value: StreamParseable>(
  _ name: String,
  payload: [UInt8],
  as type: Value.Type
) {
  Benchmark("Real \(name) - bulk discarding cross-module", configuration: payloadConfiguration) {
    benchmark in
    measurePayloadThroughput(benchmark, payload: payload) {
      blackHole(expectParses { try streamBulkDiscarding(payload, as: Value.self) })
    }
  }
}
