import Benchmark
import StreamParsing
import StreamParsingBenchmarkModels
import StreamParsingCore

// Registered after existing rows so they keep their batch positions; compares generic and key-strategy models against concrete twins.

func genericBenchmarks() {
  let generic = expectParses {
    try streamBulkDiscarding(Payloads.twitter, as: BenchmarkTwitterGeneric.Partial.self)
  }
  precondition(generic.statuses?.count == 100)
  precondition(generic.statuses?[0].user?.screen_name == "ayuu0123")
  let customText = expectParses {
    try streamBulkDiscarding(Payloads.twitter, as: BenchmarkTwitterCustomText.Partial.self)
  }
  precondition(customText.statuses?[0].user?.screen_name?.storage == "ayuu0123")
  let genericCustomText = expectParses {
    try streamBulkDiscarding(Payloads.twitter, as: BenchmarkTwitterGenericCustomText.Partial.self)
  }
  precondition(genericCustomText.statuses?[0].user?.screen_name?.storage == "ayuu0123")
  let crossModule = expectParses {
    try streamBulkDiscarding(Payloads.twitter, as: CrossModuleTwitterGeneric.Partial.self)
  }
  precondition(crossModule.statuses?[0].user?.screen_name == "ayuu0123")
  let snakeStrategy = expectParses {
    try streamBulkDiscarding(Payloads.twitter, as: BenchmarkTwitterSnakeStrategy.Partial.self)
  }
  precondition(snakeStrategy.statuses?[0].user?.screenName == "ayuu0123")
  precondition(snakeStrategy.statuses?[0].user?.followersCount != nil)
  let customStrategy = expectParses {
    try streamBulkDiscarding(Payloads.twitter, as: BenchmarkTwitterCustomStrategy.Partial.self)
  }
  precondition(customStrategy.statuses?[0].user?.screenName == "ayuu0123")
  precondition(customStrategy.statuses?[0].user?.followersCount != nil)

  addGenericBulkDiscardingRow("Twitter generic", as: BenchmarkTwitterGeneric.Partial.self)
  addGenericBulkDiscardingRow("Twitter custom text", as: BenchmarkTwitterCustomText.Partial.self)
  addGenericBulkDiscardingRow(
    "Twitter generic custom text", as: BenchmarkTwitterGenericCustomText.Partial.self
  )
  addGenericBulkDiscardingRow(
    "Twitter matched cross-module", as: CrossModuleTwitterMatched.Partial.self
  )
  addGenericBulkDiscardingRow(
    "Twitter generic cross-module", as: CrossModuleTwitterGeneric.Partial.self
  )
  addGenericBulkDiscardingRow(
    "Twitter snake strategy", as: BenchmarkTwitterSnakeStrategy.Partial.self
  )
  addGenericBulkDiscardingRow(
    "Twitter custom strategy", as: BenchmarkTwitterCustomStrategy.Partial.self
  )
}

private func addGenericBulkDiscardingRow<Value: StreamParseable>(
  _ name: String,
  as type: Value.Type
) {
  Benchmark("Real \(name) - bulk discarding", configuration: payloadConfiguration) { benchmark in
    measurePayloadThroughput(benchmark, payload: Payloads.twitter) {
      blackHole(expectParses { try streamBulkDiscarding(Payloads.twitter, as: Value.self) })
    }
  }
}
