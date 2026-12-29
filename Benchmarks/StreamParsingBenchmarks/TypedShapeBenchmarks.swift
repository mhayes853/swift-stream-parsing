import Benchmark
import Foundation
import StreamParsing
import StreamParsingCore

// Each payload is parsed by a counting sink that stores nothing and by `PartialSink` into the
// declared model. With the lexing held identical, the difference is the sink, which is the only way
// to tell a parser cost from a sink cost. No real-world row separates these shapes.

// MARK: - Synthetic shapes, one route each

// Each payload exercises one of `PartialSink`'s routes and as little else as it can. Sizes are near
// the corpus documents (300–700 KB) so the MB/s column sits on the same scale.
enum SinkReplayPayloads {
  // `matchField`, then `applyNumber` into a field.
  static let intFields = Array(Self.makeRows(count: 8_000) { row in
    (0..<8).map { field in "\"\(Self.fieldNames[field])\":\(row &* 8 &+ field)" }.joined(separator: ",")
  }.utf8)

  // The sink's `.arrayDouble` route, in long runs.
  static let doubleArray = Array(
    "{\"values\":[\(Self.makeDoubles(count: 40_000).joined(separator: ","))]}".utf8
  )

  // The `.skip` disposition: most of the bytes sit inside containers the model has no field for.
  static let nestedMiss = Array(Self.makeRows(count: 6_000) { row in
    "\"alpha\":\(row),"
      + "\"extra\":{\"a\":[\(row),\(row &+ 1),\(row &+ 2)],"
      + "\"b\":\"tail_\(row)_some_padding_text\","
      + "\"c\":{\"d\":true,\"e\":null,\"f\":\(row).5}}"
  }.utf8)

  private static let fieldNames = ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf", "hotel"]

  private static func makeRows(count: Int, _ body: (Int) -> String) -> String {
    "{\"rows\":[\((0..<count).map { "{\(body($0))}" }.joined(separator: ","))]}"
  }

  // Sixteen to eighteen significant digits with a fraction, which is what canada carries.
  private static func makeDoubles(count: Int) -> [String] {
    (0..<count).map { index in
      let sign = index % 3 == 0 ? "-" : ""
      let whole = 40 + index % 60
      let fraction = String(1_000_000_000_000 + (index &* 7_919) % 999_999_999_999)
      return "\(sign)\(whole).\(fraction)"
    }
  }
}

@StreamParseable
struct SinkIntRow: Equatable {
  var alpha: Int = 0
  var bravo: Int = 0
  var charlie: Int = 0
  var delta: Int = 0
  var echo: Int = 0
  var foxtrot: Int = 0
  var golf: Int = 0
  var hotel: Int = 0
}

@StreamParseable
struct SinkIntRows: Equatable {
  var rows: [SinkIntRow] = []
}

// Every member takes the ignore route.
@StreamParseable
struct SinkMissRow: Equatable {
  var absent0: Int = 0
  var absent1: Int = 0
  var absent2: Int = 0
  var absent3: Int = 0
  var absent4: Int = 0
  var absent5: Int = 0
  var absent6: Int = 0
  var absent7: Int = 0
}

@StreamParseable
struct SinkMissRows: Equatable {
  var rows: [SinkMissRow] = []
}

@StreamParseable
struct SinkSkipRow: Equatable {
  var alpha: Int = 0
}

@StreamParseable
struct SinkSkipRows: Equatable {
  var rows: [SinkSkipRow] = []
}

@StreamParseable
struct SinkDoubles: Equatable {
  var values: [Double] = []
}

// MARK: - Runners

private func runTypedParse<Value: StreamPartial>(
  _ payload: [UInt8], as type: Value.Type
) throws {
  let storage = UnsafeMutablePointer<Value>.allocate(capacity: 1)
  storage.initialize(to: Value.streamInitialValue())
  defer {
    storage.deinitialize(count: 1)
    storage.deallocate()
  }
  var sink = PartialSink(root: storage)
  var parser = JSONParser()
  try payload.withUnsafeBufferPointer { try parser.parse($0, into: &sink) }
  try parser.finish(into: &sink)
  precondition(sink.streamFailure == nil, "Typed parse rejected: \(sink.streamFailure!)")
  blackHole(storage.pointee)
}

private func addTypedShapePair<Value: StreamPartial>(
  _ name: String, _ payload: [UInt8], as type: Value.Type, raw: Bool = true
) {
  if raw {
    Benchmark("Typed shape \(name) - raw counting", configuration: payloadConfiguration) {
      benchmark in
      measurePayloadThroughput(benchmark, payload: payload) {
        blackHole(expectParses { try runFastParser(payload, chunk: .max) })
      }
    }
  }
  Benchmark("Typed shape \(name) - typed parse", configuration: payloadConfiguration) { benchmark in
    measurePayloadThroughput(benchmark, payload: payload) {
      expectParses { try runTypedParse(payload, as: Value.self) }
    }
  }
}

// The models must build the value the rows claim before either side is worth timing.
private func validateTypedShapes() {
  let doubles = expectParses {
    try streamBulkDiscarding(SinkReplayPayloads.doubleArray, as: SinkDoubles.Partial.self)
  }
  precondition(doubles.values?.count == 40_000)

  let ints = expectParses {
    try streamBulkDiscarding(SinkReplayPayloads.intFields, as: SinkIntRows.Partial.self)
  }
  precondition(ints.rows?.count == 8_000 && ints.rows?[7_999].hotel == 63_999)

  let missed = expectParses {
    try streamBulkDiscarding(SinkReplayPayloads.intFields, as: SinkMissRows.Partial.self)
  }
  precondition(missed.rows?.count == 8_000 && missed.rows?[0].absent0 == nil)

  let skipped = expectParses {
    try streamBulkDiscarding(SinkReplayPayloads.nestedMiss, as: SinkSkipRows.Partial.self)
  }
  precondition(skipped.rows?.count == 6_000 && skipped.rows?[5_999].alpha == 5_999)
}

func typedShapeBenchmarks() {
  validateTypedShapes()

  addTypedShapePair(
    "synthetic double array", SinkReplayPayloads.doubleArray, as: SinkDoubles.Partial.self
  )
  addTypedShapePair(
    "synthetic int fields", SinkReplayPayloads.intFields, as: SinkIntRows.Partial.self
  )
  // Every key scans the table to the end. The matched pair already registers this payload's raw
  // row.
  addTypedShapePair(
    "synthetic int fields, no key matches", SinkReplayPayloads.intFields,
    as: SinkMissRows.Partial.self, raw: false
  )
  addTypedShapePair(
    "synthetic nested miss subtrees", SinkReplayPayloads.nestedMiss,
    as: SinkSkipRows.Partial.self
  )
}
