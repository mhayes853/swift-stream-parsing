import CustomDump
import Testing

import StreamParsing
import StreamParsingCore

// A self-recursive object: `child` re-enters the same storage through the same schema, so a
// document of nested `child` keys pushes an unbounded number of *real* frames onto the sink.
// That is the only way to reach the sink's own depth overflow -- `JSONParser` rejects the depth
// one container earlier -- and it is exactly the shape the overflow has to get right.
// The frame names the schema it is part of with `StreamFrame.reentering`: a schema cannot list
// itself among its own `children`.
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
  // Past the sink's frame capacity there is no slot for a real frame, and the entry points that
  // route a key or a scalar have no depth test -- that test would sit on the hot path. The
  // overflow therefore has to push the ignored frame, or the over-deep subtree's keys are matched
  // against whatever frame is still on top and written into it.
  //
  // The driver keeps feeding after the failure is recorded, which the sink's contract permits, so
  // the routing has to carry the over-deep interior on its own.
  @Test
  func `A subtree past the depth cap does not write into the frame below it`() {
    // 200 nested `child` objects: well past the frames the sink has room for.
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

  // The sink is fed directly rather than through `JSONParser`: the parser rejects the depth one
  // container before the sink can overflow, so its cap would hide the case under test. Only the
  // token shapes this one document contains are recognised, and `streamFailure` is deliberately
  // not polled -- that is the driver shape this is about.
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
