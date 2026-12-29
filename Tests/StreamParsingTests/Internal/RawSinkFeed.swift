import StreamParsingCore

func feed<Sink: StreamParseSink & ~Copyable>(
  _ bytes: [UInt8],
  chunk: Int = .max,
  into sink: inout Sink,
  bufferCapacity: Int = 4096
) throws(JSONParsingError) {
  var parser = JSONParser(bufferCapacity: bufferCapacity)
  try streamDrive(bytes, chunk: chunk, through: &parser, into: &sink)
}

func feed<Sink: StreamParseSink & ~Copyable>(
  _ bytes: [UInt8],
  chunk: Int = .max,
  into sink: inout Sink,
  buffer: UnsafeMutableBufferPointer<UInt8>
) throws(JSONParsingError) {
  var parser = JSONParser(buffer: buffer)
  try streamDrive(bytes, chunk: chunk, through: &parser, into: &sink)
}

func feed<Sink: StreamParseSink & ~Copyable>(
  _ bytes: [UInt8],
  splitAt: Int,
  into sink: inout Sink,
  bufferCapacity: Int = 4096
) throws(JSONParsingError) {
  var parser = JSONParser(bufferCapacity: bufferCapacity)
  try bytes.withUnsafeBufferPointer { input throws(JSONParsingError) in
    let first = UnsafeBufferPointer(start: input.baseAddress, count: splitAt)
    let second = UnsafeBufferPointer(
      start: input.baseAddress! + splitAt, count: input.count &- splitAt
    )
    if !first.isEmpty { try parser.parse(first, into: &sink) }
    if !second.isEmpty { try parser.parse(second, into: &sink) }
  }
  try parser.finish(into: &sink)
}

// Exercises the single-byte entry point rather than 1-byte chunks.
func feedByByte<Sink: StreamParseSink & ~Copyable>(
  _ bytes: [UInt8],
  into sink: inout Sink,
  bufferCapacity: Int = 4096
) throws(JSONParsingError) {
  var parser = JSONParser(bufferCapacity: bufferCapacity)
  for byte in bytes {
    try parser.parse(byte: byte, into: &sink)
  }
  try parser.finish(into: &sink)
}

private func streamDrive<Sink: StreamParseSink & ~Copyable>(
  _ bytes: [UInt8],
  chunk: Int,
  through parser: inout JSONParser,
  into sink: inout Sink
) throws(JSONParsingError) {
  try bytes.withUnsafeBufferPointer { input throws(JSONParsingError) in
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

// `Span` is only valid for the call; copying via buffer pointer avoids per-byte uniqueness checks.
func streamCopy(_ span: Span<UInt8>) -> [UInt8] {
  span.withUnsafeBufferPointer { [UInt8]($0) }
}
