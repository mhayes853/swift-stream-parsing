import Benchmark
import StreamParsing
import StreamParsingCore

// What the convenience layer costs. The rows of a shape share one payload, chunking and
// configuration, so they subtract, which the `Fast ...`, `Stream ...` and `Real ...` rows do not.
//
//   null sink      the parser with its events thrown away
//   partial sink   `JSONParser` + `PartialSink` directly
//   stream         `PartialsStream`: `PartialSink` plus owned storage, throw latch and `Sequence`
//                  entry point
//
// partial sink − null sink is what routing a token into a value costs. stream − partial sink is
// what the wrapper costs. The counting-sink tier is `Fast <shape> - ...` / `Real <corpus> - ...`.

// MARK: - Null sink

// The collapsed `key` and `string` are overridden, as in every serious sink, so the floor is not
// measuring three calls where a sink would take one.
struct NullSink: StreamParseSink {
  var streamFailure: StreamSinkFailure? { nil }

  mutating func beginObject() -> StreamContainerDisposition { .stream }
  mutating func endObject() {}
  mutating func beginArray() -> StreamContainerDisposition { .stream }
  mutating func endArray() {}

  mutating func key(_ bytes: Span<UInt8>) {}

  mutating func stringBegin() {}
  mutating func stringChunk(_ bytes: Span<UInt8>) {}
  mutating func stringEnd() {}

  mutating func number(_ bytes: Span<UInt8>, info: NumberInfo) {}
  mutating func boolean(_ value: Bool) {}
  mutating func null() {}
}

// MARK: - Feeding

enum LayerFeed {
  case bulk
  case chunks(Int)
  case byteByByte

  var name: String {
    switch self {
    case .bulk: "bulk"
    case .chunks(let size) where size >= 1_024: "\(size / 1_024)KB chunks"
    case .chunks(let size): "\(size)B chunks"
    case .byteByByte: "byte by byte"
    }
  }
}

// Shared by the two sink tiers so that a chunk boundary falls in the same place for both.
private func feed<Sink: StreamParseSink & ~Copyable>(
  _ payload: [UInt8],
  _ mode: LayerFeed,
  into sink: inout Sink
) throws {
  var parser = JSONParser(bufferCapacity: 4_096)
  switch mode {
  case .byteByByte:
    for byte in payload {
      try parser.parse(byte: byte, into: &sink)
    }
  case .bulk, .chunks:
    let size = if case .chunks(let size) = mode { size } else { Int.max }
    try payload.withUnsafeBufferPointer { buffer in
      var offset = 0
      while offset < buffer.count {
        let count = min(size, buffer.count - offset)
        let slice = UnsafeBufferPointer(start: buffer.baseAddress! + offset, count: count)
        try parser.parse(slice, into: &sink)
        offset += count
      }
    }
  }
  try parser.finish(into: &sink)
}

func runLayerNullSink(_ payload: [UInt8], _ mode: LayerFeed) throws {
  var sink = NullSink()
  try feed(payload, mode, into: &sink)
  blackHole(sink.streamFailure)
}

// The same allocated root storage a `PartialsStream` owns, without the wrapper's per call cost.
func runLayerPartialSink<Value: StreamPartial>(
  _ payload: [UInt8],
  _ mode: LayerFeed,
  as type: Value.Type
) throws {
  let storage = UnsafeMutablePointer<Value>.allocate(capacity: 1)
  storage.initialize(to: Value.streamInitialValue())
  defer {
    storage.deinitialize(count: 1)
    storage.deallocate()
  }
  var sink = PartialSink(root: storage)
  try feed(payload, mode, into: &sink)
  // A sink rejection is recorded rather than thrown, so a model that does not fit its payload would
  // measure the bail-out path and read as a fast row. The hand-edited structure-only models are the
  // ones at risk: a rename can turn an ignored key into a type mismatch.
  precondition(sink.streamFailure == nil, "Partial sink rejected the payload: \(sink.streamFailure!)")
  blackHole(storage.pointee)
}

func runLayerStream<Value: StreamParseable>(
  _ payload: [UInt8],
  _ mode: LayerFeed,
  as type: Value.Type
) throws {
  var stream = PartialsStream<Value>(from: .json())
  switch mode {
  case .byteByByte:
    for byte in payload {
      try stream.next(byte)
    }
  case .bulk:
    try stream.next(payload)
  case .chunks(let size):
    var index = payload.startIndex
    while index < payload.endIndex {
      let end = payload.index(index, offsetBy: size, limitedBy: payload.endIndex)
        ?? payload.endIndex
      try stream.next(payload[index..<end])
      index = end
    }
  }
  blackHole(try stream.finishPartial())
}

// MARK: - Registration

private func addLayerRows<Value: StreamParseable>(
  _ name: String,
  _ payload: [UInt8],
  as type: Value.Type,
  modes: [LayerFeed]
) {
  for mode in modes {
    Benchmark("Layer \(name) \(mode.name) - null sink", configuration: payloadConfiguration) {
      benchmark in
      measurePayloadThroughput(benchmark, payload: payload) {
        blackHole(expectParses { try runLayerNullSink(payload, mode) })
      }
    }

    Benchmark("Layer \(name) \(mode.name) - partial sink", configuration: payloadConfiguration) {
      benchmark in
      measurePayloadThroughput(benchmark, payload: payload) {
        blackHole(expectParses { try runLayerPartialSink(payload, mode, as: Value.Partial.self) })
      }
    }

    Benchmark("Layer \(name) \(mode.name) - stream", configuration: payloadConfiguration) {
      benchmark in
      measurePayloadThroughput(benchmark, payload: payload) {
        blackHole(expectParses { try runLayerStream(payload, mode, as: Value.self) })
      }
    }
  }
}

// Where the partial sink's time goes: routing, or the values themselves. The structure model enters
// the same containers but has no scalar key that matches, so only the matched row writes a value.
private func addValueMaterializationRows<Value: StreamPartial>(
  _ name: String,
  _ payload: [UInt8],
  structureOnly type: Value.Type
) {
  Benchmark("Layer \(name) bulk - partial sink, no values", configuration: payloadConfiguration) {
    benchmark in
    measurePayloadThroughput(benchmark, payload: payload) {
      blackHole(expectParses { try runLayerPartialSink(payload, .bulk, as: Value.self) })
    }
  }
}

func layerOverheadBenchmarks() {
  // Small payloads carry a byte by byte row, where a tier's per call cost is the largest share of
  // the total. The large ones carry the 16 KB they would arrive in, and `LLM message` carries both
  // because it is the document the convenience layer exists for.
  addLayerRows(
    "Flat struct", Payloads.flat, as: BenchmarkProfile.Partial.self,
    modes: [.bulk, .byteByByte]
  )
  addLayerRows(
    "Array of structs", Payloads.userList, as: BenchmarkUserList.Partial.self,
    modes: [.bulk, .chunks(64), .byteByByte]
  )
  addLayerRows(
    "Long string", Payloads.document, as: BenchmarkDocument.Partial.self,
    modes: [.bulk, .byteByByte]
  )
  addLayerRows(
    "Dictionary", Payloads.counts, as: BenchmarkCounts.Partial.self,
    modes: [.bulk, .byteByByte]
  )
  addLayerRows(
    "Twitter", Payloads.twitter, as: BenchmarkTwitterMatched.Partial.self,
    modes: [.bulk, .chunks(16_384)]
  )
  addLayerRows(
    "CITM catalog", Payloads.citmCatalog, as: BenchmarkCITM.Partial.self,
    modes: [.bulk, .chunks(16_384)]
  )
  addLayerRows(
    "LLM message", Payloads.llmMessage, as: BenchmarkLLMMessage.Partial.self,
    modes: [.bulk, .chunks(16_384), .byteByByte]
  )

  addValueMaterializationRows(
    "Twitter", Payloads.twitter, structureOnly: BenchmarkTwitterStructure.Partial.self
  )
  addValueMaterializationRows(
    "LLM message", Payloads.llmMessage, structureOnly: BenchmarkLLMMessageStructure.Partial.self
  )

  // A dictionary's control removes only the scalar conversion, so if `CITM catalog` or `Dictionary`
  // barely moves, the cost is in `enterKey` and the entry rather than in the value.
  addValueMaterializationRows(
    "Array of structs", Payloads.userList, structureOnly: BenchmarkUserListStructure.Partial.self
  )
  addValueMaterializationRows(
    "Dictionary", Payloads.counts, structureOnly: BenchmarkCountsStructure.Partial.self
  )
  addValueMaterializationRows(
    "CITM catalog", Payloads.citmCatalog, structureOnly: BenchmarkCITMStructure.Partial.self
  )
}
