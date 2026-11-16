import Benchmark
import StreamParsing
import StreamParsingCore

// What converting the finished partial into the model costs, which the real-world rows never pay:
// their models are partials, whose strict conversion is the identity. Each document is parsed to
// the partial (`- partial`) and to the model (`- model`, through `parse(_:from:)`), so the gap is
// the standard-library conversion of 2,000 elements: `Array` and `Dictionary`'s
// `init?(streamPartial:)`, and a macro-generated struct's per element.

@StreamParseable
struct ModelDoubles {
  var values: [Double] = []
}

@StreamParseable
struct ModelStrings {
  var values: [String] = []
}

@StreamParseable
struct ModelTable {
  var values: [String: Int] = [:]
}

@StreamParseable
struct ModelPoint {
  var x: Int
  var y: Int
  var label: String
}

@StreamParseable
struct ModelPoints {
  var values: [ModelPoint] = []
}

private enum ModelPayloads {
  static let count = 2_000

  static func document(_ body: String) -> [UInt8] {
    let text: String = "{\"values\":" + body + "}"
    return Array(text.utf8)
  }

  static let doubles: [UInt8] = document(
    "[" + (0..<count).map { (index: Int) -> String in String(Double(index) * 1.25) }
      .joined(separator: ",") + "]"
  )
  static let strings: [UInt8] = document(
    "[" + (0..<count).map { (index: Int) -> String in "\"value \(index)\"" }
      .joined(separator: ",") + "]"
  )
  static let table: [UInt8] = document(
    "{" + (0..<count).map { (index: Int) -> String in "\"key\(index)\":\(index)" }
      .joined(separator: ",") + "}"
  )
  static let points: [UInt8] = document(
    "[" + (0..<count).map { (index: Int) -> String in
      "{\"x\":\(index),\"y\":\(index &* 3),\"label\":\"p\(index)\"}"
    }.joined(separator: ",") + "]"
  )
}

func modelConversionBenchmarks() {
  func rows<Value: StreamParseable>(_ name: String, _ payload: [UInt8], _ type: Value.Type) {
    // Validated once at registration: a document the model stopped accepting would time a throw.
    let model: Value = expectParses { try payload.parse(Value.self, from: .json()) }
    blackHole(model)

    Benchmark("Model 2000 \(name) - partial", configuration: payloadConfiguration) { benchmark in
      measurePayloadThroughput(benchmark, payload: payload) {
        blackHole(expectParses { try streamBulkDiscarding(payload, as: Value.self) })
      }
    }
    Benchmark("Model 2000 \(name) - model", configuration: payloadConfiguration) { benchmark in
      measurePayloadThroughput(benchmark, payload: payload) {
        blackHole(expectParses { try payload.parse(Value.self, from: .json()) })
      }
    }
  }

  rows("Double", ModelPayloads.doubles, ModelDoubles.self)
  rows("String", ModelPayloads.strings, ModelStrings.self)
  rows("String: Int", ModelPayloads.table, ModelTable.self)
  rows("struct", ModelPayloads.points, ModelPoints.self)
}
