import CustomDump
import Testing

import StreamParsing
import StreamParsingCore

// Re-enters the same storage to exceed `PartialSink`'s own depth cap (`JSONParser` rejects one
// level earlier).
private let depthNodeSchema = StreamSchema(
  shape: .object,
  matchField: { key in
    let bytes = key.withUnsafeBufferPointer { Array($0) }
    if bytes == Array("name".utf8) { return 0 }
    if bytes == Array("child".utf8) { return 1 }
    return -1
  },
  applyString: { storage, field, bytes, info in
    guard field == 0 else { return .unsupported }
    return storage.assumingMemoryBound(to: DepthNode.self).pointee.name
      .streamAppend(utf8: bytes, info: info)
  },
  enterField: { storage, field in
    guard field == 1 else { return nil }
    return StreamFrame(storage: storage, childIndex: StreamFrame.reentering)
  }
)

private struct DepthNode: StreamInitializable, StreamParseableObject {
  var name = StreamString()

  static func streamInitialValue() -> Self { Self() }

  static var streamSchema: StreamSchema { depthNodeSchema }
}

@Suite
struct `PartialSink depth overflow tests` {
  @Test
  func `A subtree past the depth cap does not write into the frame below it`() {
    let depth = 200
    let json = Array(
      (String(repeating: #"{"child":"#, count: depth)
        + #"{"name":"leaked"}"#
        + String(repeating: "}", count: depth)).utf8
    )

    let storage = UnsafeMutablePointer<DepthNode>.allocate(capacity: 1)
    storage.initialize(to: DepthNode.streamInitialValue())
    defer {
      storage.deinitialize(count: 1)
      storage.deallocate()
    }
    var sink = PartialSink(root: storage)
    json.withUnsafeBufferPointer { Self.feed($0, into: &sink) }

    expectNoDifference(sink.streamFailure?.reason, .depthExceeded)
    expectNoDifference(String(storage.pointee.name), "")
  }

  // Fed directly without polling `streamFailure` because `JSONParser` rejects the depth before the
  // sink overflows.
  private static func feed(_ json: UnsafeBufferPointer<UInt8>, into sink: inout PartialSink) {
    let quote = UInt8(ascii: "\"")
    var index = 0
    while index < json.count {
      switch json[index] {
      case UInt8(ascii: "{"):
        _ = sink.beginObject()
        index += 1
      case UInt8(ascii: "}"):
        sink.endObject()
        index += 1
      case quote:
        var end = index + 1
        while json[end] != quote { end += 1 }
        let body = UnsafeBufferPointer(
          start: json.baseAddress! + index + 1, count: end - index - 1
        )
        if end + 1 < json.count, json[end + 1] == UInt8(ascii: ":") {
          sink.key(Span(_unsafeElements: body))
        } else {
          sink.string(Span(_unsafeElements: body))
        }
        index = end + 1
      default:
        index += 1
      }
    }
    sink.commit()
  }
}
