import StreamParsing
import StreamParsingCore

func parsePartial<Root: StreamPartial>(
  _ json: String, into value: inout Root, chunk: Int = .max
) throws {
  try withUnsafeMutablePointer(to: &value) { pointer in
    var parser = JSONParser()
    var sink = PartialSink(root: pointer)
    let bytes = Array(json.utf8)
    try bytes.withUnsafeBufferPointer { input in
      var i = 0
      while i < input.count {
        let count = min(chunk, input.count - i)
        try parser.parse(
          UnsafeBufferPointer(start: input.baseAddress! + i, count: count), into: &sink
        )
        i += count
      }
    }
    try parser.finish(into: &sink)
  }
}

// Returns `nil` for accepted input or a grammar error; callers pass well-formed documents.
func streamFailureReason<Root: StreamPartial>(
  _ json: String, into value: inout Root, chunk: Int = .max
) -> StreamSinkFailure.Reason? {
  do {
    try parsePartial(json, into: &value, chunk: chunk)
    return nil
  } catch let error as JSONParsingError {
    guard case .sinkRejectedToken(let failure) = error.reason else { return nil }
    return failure.reason
  } catch {
    return nil
  }
}

func streamFailureReason<Root: StreamPartial>(
  _ json: String, as type: Root.Type, chunk: Int = .max
) -> StreamSinkFailure.Reason? {
  var value = Root.streamInitialValue()
  return streamFailureReason(json, into: &value, chunk: chunk)
}
