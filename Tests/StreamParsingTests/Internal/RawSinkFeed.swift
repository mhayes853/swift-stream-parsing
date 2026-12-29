import StreamParsingCore

// A chunk boundary is the only way to reach the parser's carry-over buffer, so the same document is
// usually run at several chunk sizes and at `.max`.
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

// A single boundary at a chosen byte, which a fixed chunk size can never place exactly.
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

// Takes the parser's single-byte entry point: a different code path, not just the smallest chunk
// size.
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

// A `Span` a sink is handed is only valid for the duration of the call, so a recording sink has to
// copy. This is one `memcpy`; appending index by index checks uniqueness on every element.
func streamCopy(_ span: Span<UInt8>) -> [UInt8] {
  span.withUnsafeBufferPointer { [UInt8]($0) }
}
