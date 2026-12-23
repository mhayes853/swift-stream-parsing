import CustomDump
import Foundation
import Testing

import StreamParsing
import StreamParsingCore

// The structural run's 64-byte block path (JSONParserBlocks.swift) against the per-byte ladder it
// restates. The scalar loop is the reference, and it is reachable two ways: a chunk of fewer than
// 64 bytes can never enter the block path at all, and `blockWalkEnabled = false` turns it off at
// any chunking. Both are used below — the switch is what makes "the same bytes, the same
// chunking, the two paths" a fair comparison, which is the only comparison that pins the event
// stream exactly (how a string is cut into `stringChunk` calls is a property of the chunking).
//
// Every assertion is on the raw call sequence with the bytes each call carried, plus the error's
// reason and byte offset. Nothing is normalised.
@Suite
struct StructuralBlockWalkTests {
  // MARK: - The probe

  private struct ProbeSink: StreamParseSink {
    var calls = [String]()

    mutating func beginObject() -> StreamContainerDisposition {
      self.calls.append("{")
      return .stream
    }

    mutating func endObject() { self.calls.append("}") }

    mutating func beginArray() -> StreamContainerDisposition {
      self.calls.append("[")
      return .stream
    }

    mutating func endArray() { self.calls.append("]") }

    mutating func key(_ bytes: Span<UInt8>) {
      self.calls.append("key:\(Self.text(bytes))")
    }

    mutating func stringBegin() { self.calls.append("str(") }
    mutating func stringChunk(_ bytes: Span<UInt8>) {
      self.calls.append("chunk:\(Self.text(bytes))")
    }
    mutating func stringEnd() { self.calls.append("str)") }
    mutating func string(_ bytes: Span<UInt8>) {
      self.calls.append("string:\(Self.text(bytes))")
    }

    mutating func number(_ bytes: Span<UInt8>, info: NumberInfo) {
      self.calls.append(
        "num:\(Self.text(bytes)):\(info.magnitude):\(info.exponent):\(info.digitCount)"
      )
    }

    mutating func boolean(_ value: Bool) { self.calls.append("bool:\(value)") }
    mutating func null() { self.calls.append("null") }

    var streamFailure: StreamSinkFailure? { nil }

    private static func text(_ bytes: Span<UInt8>) -> String {
      String(decoding: streamCopy(bytes), as: UTF8.self)
    }
  }

  private struct Outcome: Equatable {
    var calls: [String]
    var errorReason: String?
    var errorOffset: Int?
  }

  // `chunk == nil` selects the byte-fed entry point, which can never reach the block path.
  private static func run(
    _ bytes: [UInt8], chunk: Int?, blocks: Bool
  ) -> Outcome {
    var parser = JSONParser()
    parser.blockWalkEnabled = blocks
    var sink = ProbeSink()
    var outcome = Outcome(calls: [], errorReason: nil, errorOffset: nil)
    do {
      if let chunk {
        try bytes.withUnsafeBufferPointer { input in
          var index = 0
          while index < input.count {
            let end = Swift.min(index &+ chunk, input.count)
            try parser.parse(UnsafeBufferPointer(rebasing: input[index..<end]), into: &sink)
            index = end
          }
          if input.isEmpty { try parser.parse(input, into: &sink) }
        }
      } else {
        for byte in bytes { try parser.parse(byte: byte, into: &sink) }
      }
      try parser.finish(into: &sink)
    } catch let failure as JSONParsingError {
      outcome.errorReason = String(describing: failure.reason)
      outcome.errorOffset = failure.byteOffset
    } catch {
      outcome.errorReason = "unknown"
    }
    outcome.calls = sink.calls
    return outcome
  }

  // The block path off is the oracle, at the same chunking. Only chunkings of at least 64 bytes
  // can reach the walk (`consumeStructuralRun` gates on `to - from >= 64`), so a smaller one would
  // run identical code on both sides and could never disagree.
  private static func expectAgreement(
    _ bytes: [UInt8],
    _ label: @autoclosure () -> String,
    chunks: [Int?] = [64, 100, 127, 4096, .max]
  ) {
    for chunk in chunks {
      let expected = Self.run(bytes, chunk: chunk, blocks: false)
      let actual = Self.run(bytes, chunk: chunk, blocks: true)
      if actual != expected {
        expectNoDifference(
          actual, expected, "\(label()) chunk \(chunk.map(String.init) ?? "byte")"
        )
      }
    }
  }

  // MARK: - Hand-written shapes

  private static let documents: [(name: String, bytes: [UInt8])] = {
    var cases = [(String, [UInt8])]()
    func add(_ name: String, _ text: String) { cases.append((name, Array(text.utf8))) }
    func add(_ name: String, _ bytes: [UInt8]) { cases.append((name, bytes)) }

    add("flat object", #"{"a":1,"b":"two","c":true,"d":false,"e":null,"f":[1,2,3]}"#)
    add("nested", #"{"a":{"b":{"c":[[[1]]]}},"d":[{"e":[]},{}]}"#)
    add("numbers", #"[1,-2.5e-3,0,1E+10,12345678901234567890,0.5,-0,1e2]"#)
    add("pretty", "{\n  \"a\" : 1 ,\n  \"b\" : [ 1 , 2 ]\n}\n")
    add("escaped values", #"{"a":"x\"y","b":"\\","c":"\u00e9\n\t","d":"plain"}"#)
    add("escaped keys", #"{"a\"b":1,"c\\":2,"\u0041":3}"#)
    add("non-ASCII", #"{"k":"héllo ✓ 𝄞","é":"ünïcödé"}"#)
    add("long string", "{\"k\":\"\(String(repeating: "x", count: 300))\"}")
    add("long non-ASCII", "{\"k\":\"\(String(repeating: "é✓", count: 90))\"}")
    add("long key", "{\"\(String(repeating: "k", count: 200))\":1}")
    add("empty containers", #"[{},[],{"a":{}},[[],[]],""]"#)
    add("string of brackets", #"{"a":"{[,:]}\"","b":"]}"}"#)
    add("tiny", #"1"#)
    add("bare string", #""just a string""#)
    // Error shapes: the byte the scalar ladder names has to be the byte the block path names.
    add("12abc", #"[12abc]"#)
    add("bad literal", #"[tru,1]"#)
    add("bad literal long", #"[truX]"#)
    add("stray byte", #"{"a":#}"#)
    add("stray backslash", #"{"a":\}"#)
    add("uppercase literal", #"[TRUE]"#)
    add("mismatched close", #"[1,2}"#)
    add("mismatched close object", #"{"a":1]"#)
    add("trailing content", #"{"a":1} x"#)
    // Indented numeric arrays, which the walk hands to `fuseNumberRun`.
    add("indented numbers", "{\"v\": [\n    -0.12345678,\n    1,\n    2.5e3,\n    0\n  ]}")
    add("indented numbers then string", "[\n  1,\n  2,\n  \"s\",\n  3\n]")
    add("indented number error", "[\n  1,\n  2x,\n  3\n]")
    add("indented bad number", "[\n  1,\n  1.2.3\n]")
    add("indented control byte", "[\n  1,\n \u{1} 2\n]")
    add("indented trailing comma", "[\n  1,\n  2,\n]")
    add("indented pairs", "[\n  [\n    1.5,\n    -2\n  ],\n  [\n    3,\n    4e1\n  ]\n]")
    // A key's closing quote followed by something other than its colon.
    add("key then comma", #"{"a","b":1}"#)
    add("key then close", #"{"a"}"#)
    add("key then value", #"{"a"1}"#)
    add("key then double colon", #"{"a"::1}"#)
    add("key colon close", #"{"a":}"#)
    add("key spaced colon", "{\"a\" :1,\"b\"\n:\"x\",\"c\"\t: true}")
    // A string value's closing quote followed by a comma, and by everything that is not one.
    add("string then comma", #"["a","b",{"c":"d","e":"f"},["g","h"]]"#)
    add("string then spaced comma", "[\"a\" ,\"b\"\n,\"c\"\t, \"d\"]")
    add("string then trailing comma", #"["a",]"#)
    add("string then trailing comma in object", #"{"a":"b",}"#)
    add("string then double comma", #"["a",,"b"]"#)
    add("root string then comma", #""a","#)
    add("root string then comma and value", #""a","b""#)
    add("string then comma then colon", #"{"a":"b",:"c"}"#)
    add("string then comma then value in object", #"{"a":"b",1}"#)
    add("string then comma then close", #"["a",}"#)
    add("string then wrong close", #"{"a":"b"]"#)
    add("bad number", #"[1.2.3]"#)
    add("leading zero", #"[01]"#)
    add("control in string", Array(#"{"a":"x"#.utf8) + [0x01] + Array(#"y"}"#.utf8))
    add("invalid UTF-8 truncated", Array(#"{"a":"x"#.utf8) + [0xE2, 0x28] + Array(#"y"}"#.utf8))
    add("invalid UTF-8 continuation", Array(#"{"a":"x"#.utf8) + [0x80] + Array(#"y"}"#.utf8))
    add("invalid UTF-8 surrogate", Array(#"{"a":"x"#.utf8) + [0xED, 0xA0, 0x80] + Array(#"y"}"#.utf8))
    add("invalid UTF-8 overlong", Array(#"{"a":"x"#.utf8) + [0xC0, 0x80] + Array(#"y"}"#.utf8))
    add("invalid UTF-8 in key", Array(#"{"k"#.utf8) + [0xC0, 0x80] + Array(#"":1}"#.utf8))
    add("non-ASCII outside string", Array(#"{"a":"#.utf8) + [0xC3, 0xA9] + Array("}".utf8))
    add("unterminated string", #"{"a":"x"#)
    add("unterminated container", #"{"a":[1,2"#)
    add("trailing backslash", #"{"a":"x\"#)
    add("bad escape", #"{"a":"x\qy"}"#)
    add("lone surrogate", #"{"a":"\ud834 "}"#)
    return cases
  }()

  // Each document is swept across the 64-byte grid by padding in front of it, so every feature
  // lands at every alignment — including strings, numbers, literals and escapes cut by a block
  // edge, and block edges falling inside strings.
  @Test(arguments: Self.documents.indices)
  func `The block walk and the scalar ladder agree at every alignment`(index: Int) {
    let document = Self.documents[index]
    for pad in 0..<70 {
      let spaces = Array(repeating: UInt8(0x20), count: pad)
      Self.expectAgreement(spaces + document.bytes, "\(document.name) pad \(pad)")
    }
  }

  // The same sweep inside a container, so the padded prefix is real structure rather than
  // leading whitespace: every feature meets the grid after a key, a colon and a comma too.
  @Test(arguments: Self.documents.indices)
  func `The block walk agrees with a structural prefix in front of it`(index: Int) {
    let document = Self.documents[index]
    for pad in [0, 1, 7, 31, 60, 61, 62, 63, 64, 65, 66, 70] {
      let key = Array("{\"\(String(repeating: "p", count: pad))\":".utf8)
      Self.expectAgreement(key + document.bytes + Array("}".utf8), "\(document.name) key \(pad)")
    }
  }

  // Truncation at every byte: a chunk boundary and the end of the document put the same cuts in
  // front of the walk, and every prefix has to fail (or not) identically.
  @Test
  func `Every truncation of a swept document agrees`() {
    let full = Array(
      #"{"a":"x\"y\\","b":"héllo ✓","c":[1,2,{"d":null}],"e":true,"f":12345678901}"#.utf8
    )
    for pad in [0, 13, 60, 63, 64, 70] {
      let padded = Array(repeating: UInt8(0x20), count: pad) + full
      for end in 0...padded.count {
        Self.expectAgreement(Array(padded[0..<end]), "pad \(pad) truncated at \(end)")
      }
    }
  }

  // A string of every length around the block size, at every alignment: the shape that decides
  // whether the extent is settled by the quote bits or handed back to the scalar loop.
  @Test
  func `Strings of every length around the grid agree`() {
    for length in [0, 1, 60, 61, 62, 63, 64, 65, 66, 127, 128, 129, 200] {
      for suffix in ["", "\\\"", "\\\\", "é", "✓", "\\n", "\\u00e9"] {
        let body = String(repeating: "s", count: length) + suffix
        for pad in [0, 1, 7, 31, 62, 63, 64] {
          let document =
            Array(repeating: UInt8(0x20), count: pad)
            + Array("{\"\(body)\":\"\(body)\",\"k\":[\"\(body)\",1]}".utf8)
          Self.expectAgreement(
            document, "length \(length) suffix \(suffix) pad \(pad)",
            chunks: [64, 100, 4096, .max]
          )
        }
      }
    }
  }

  // A string that does not close in the block it opens in is scanned from the block's edge, not
  // from its opening quote, when the classifier saw no backslash in the rest of the block. So
  // every byte that could matter is put at every position on both sides of that edge: a
  // non-ASCII scalar (valid, and invalid), an escape, an escaped quote, a control byte, and
  // nothing at all -- as a key and as a value, behind a non-ASCII string that sets the block's
  // flag for an ASCII one, and with the opening quote at every offset of the grid.
  private static let edgeFeatures: [(name: String, bytes: [UInt8])] = [
    ("plain", []),
    ("non-ASCII", Array("é".utf8)),
    ("three-byte", Array("✓".utf8)),
    ("escape", Array("\\n".utf8)),
    ("escaped quote", Array("\\\"".utf8)),
    ("escaped backslash", Array("\\\\".utf8)),
    ("unicode escape", Array("\\u00e9".utf8)),
    ("control", [0x01]),
    ("invalid UTF-8", [0xC0, 0x80]),
    ("truncated UTF-8", [0xE2, 0x28]),
  ]

  private static func edgeBody(length: Int, feature: [UInt8], at position: Int) -> [UInt8] {
    var body = [UInt8](repeating: UInt8(ascii: "s"), count: length)
    body.insert(contentsOf: feature, at: Swift.min(position, length))
    return body
  }

  private static func edgeDocument(pad: Int, body: [UInt8], shape: Int) -> [UInt8] {
    let spaces = [UInt8](repeating: 0x20, count: pad)
    let quote: [UInt8] = [0x22]
    switch shape {
    case 0:
      // A value, then a second one so the walk has to carry on correctly past the first.
      return spaces + Array("[".utf8) + quote + body + quote + Array(", \"t\", 1]".utf8)
    case 1:
      // A key and its value.
      return spaces + Array("{".utf8) + quote + body + quote + Array(": ".utf8) + quote + body
        + quote + Array("}".utf8)
    default:
      // A non-ASCII string in front, so the block's flag is set for the string behind it.
      return spaces + Array("[\"é\", ".utf8) + quote + body + quote + Array("]".utf8)
    }
  }

  @Test(arguments: Self.edgeFeatures.indices)
  func `A string crossing a block edge agrees wherever its bytes fall`(index: Int) {
    let feature = Self.edgeFeatures[index]
    for pad in [0, 1, 2, 3, 15, 16, 17, 31, 47, 48, 56, 60, 61, 62, 63, 64, 65] {
      for length in [70, 150] {
        for position in 0...length where length == 70 || position % 7 == 0 || position > 140 {
          let body = Self.edgeBody(length: length, feature: feature.bytes, at: position)
          for shape in 0..<3 {
            Self.expectAgreement(
              Self.edgeDocument(pad: pad, body: body, shape: shape),
              "\(feature.name) at \(position) of \(length) pad \(pad) shape \(shape)",
              chunks: [64, 100, .max]
            )
          }
        }
      }
    }
  }

  // The opening quote at every offset of the block and the closing quote at every distance past
  // the edge, including on it and directly after it.
  @Test
  func `A string closing at every distance past the block edge agrees`() {
    for pad in 0..<66 {
      for length in 0..<140 {
        for feature in [[], Array("é".utf8)] as [[UInt8]] {
          let body = Self.edgeBody(length: length, feature: feature, at: length)
          Self.expectAgreement(
            Self.edgeDocument(pad: pad, body: body, shape: 0),
            "length \(length) pad \(pad) feature \(feature.count)", chunks: [.max]
          )
        }
      }
    }
  }

  // The same strings with the chunk ending at every byte from the first block's edge on: the
  // edge scan starts at `p + 64`, which is the chunk end when the chunk is exactly one block, and
  // a string the chunk cuts has to reach `consumeStringRun` exactly as the ladder hands it over.
  @Test(arguments: Self.edgeFeatures.indices)
  func `A string crossing a block edge agrees when the chunk cuts it anywhere`(index: Int) {
    let feature = Self.edgeFeatures[index]
    for pad in [0, 2, 17, 61, 62, 63] {
      for position in [0, 30, 58, 59, 60, 61, 62, 63, 64, 65, 66, 100] {
        let body = Self.edgeBody(length: 100, feature: feature.bytes, at: position)
        for shape in 0..<3 {
          Self.expectAgreement(
            Self.edgeDocument(pad: pad, body: body, shape: shape),
            "\(feature.name) at \(position) pad \(pad) shape \(shape)",
            chunks: Array(64...190)
          )
        }
      }
    }
  }

  // Numbers and literals cut by the grid at every offset.
  @Test
  func `Tokens cut by a block edge agree`() {
    for pad in 0..<70 {
      let spaces = Array(repeating: UInt8(0x20), count: pad)
      for body in [
        "[12345678901234567890,1]", "[true,false,null]", "[-0.5e-12]", "[1234,5678]",
        "[1e]", "[nul]",
      ] {
        Self.expectAgreement(
          spaces + Array(body.utf8), "\(body) pad \(pad)", chunks: [64, 100, 4096, .max]
        )
      }
    }
  }

  // The walk reads a number's end off the block's `scalar_end` mask (whitespace, `,`, brackets)
  // rather than scanning the number class. Every shape where those two disagree -- a number run
  // into a letter, a quote, a colon, a stray sign -- has to come out of the scalar ladder's mouth
  // unchanged, and every valid terminator has to end the token where the ladder ends it. The
  // trailing pad keeps a whole block ahead of the token at every alignment, so the mask path (not
  // the block-edge fallback) is what runs.
  @Test
  func `Number extents read from the block masks agree with the ladder`() {
    let bodies = [
      // Valid, one per terminator.
      "[1,2]", "[1 ,2]", "[1\n,2]", "[1\t]", "[1\r\n]", "[ 1 ]", "{\"a\":1}", "{\"a\":1 }",
      "[[1],[2]]", "[-0]", "[0]", "[1.5,2.5e3,-1E-2,1e+9]", "[12345678,123456789,1234567890123456789]",
      "[0.1234567890123456789,99999999999999999999999]", "7", "7 ", "-7.25e1\n",
      // Malformed: the mask extent is longer than the number class run.
      "[12abc]", "[12abc,1]", "[12 abc]", "[12\"x\"]", "{\"a\":12:3}", "[12true]", "[1e5x,2]",
      "[12\\n]", "[12_000]", "[1/2]", "[0x10]", "[1'2]", "12abc", "12\"",
      // Malformed inside the number class: the grammar walk's own rejections.
      "[1.2.3]", "[01]", "[-]", "[--1]", "[1-2]", "[1+2]", "[1e]", "[1e+]", "[1.]", "[-.5]",
      "[1..2]", "[1ee2]", "[+1]", "[.5]", "[1.e2]", "[00]", "[-01]",
      // Long enough to cross a block edge at several pads: the edge fallback scans from the edge,
      // so garbage on either side of it has to come back to the ladder too.
      "[12abc345,1]", "[1234567890123456789012345abc,1]", "[123456789012345678901234567890,1]",
      "[1234567890.1234567890e-1234567890 ,1]", "[1234567890123456789\"x\"]",
      // Openers directly after a number: on the bracket class bit, so they end the extent.
      "[12[3]]", "[12{}]", "{\"a\":12{\"b\":1}}",
      // Mismatched or stray closers after a number.
      "[1}", "{\"a\":1]", "1]", "1}", "1,",
    ]
    let tail = Array(repeating: UInt8(0x20), count: 64)
    for pad in 0..<66 {
      let spaces = Array(repeating: UInt8(0x20), count: pad)
      for body in bodies {
        Self.expectAgreement(
          spaces + Array(body.utf8) + tail, "\(body.debugDescription) pad \(pad)", chunks: [64, 100, 4096, .max]
        )
      }
    }
  }

  // The ladder signals for the walk on indentation (two whitespace bytes, a block ahead) and the
  // walk hands back any block it will not judge. Bytes that look like whitespace to a `<= space`
  // test but are not -- and blocks the walk refuses right where it was entered -- must end in the
  // ladder's error arm (or carry on), never in the two handing the same byte back and forth.
  @Test
  func `A block the walk refuses where it was signalled cannot loop`() {
    let tail = String(repeating: " ", count: 80)
    let bodies: [[UInt8]] = [
      Array("[1,\n  ".utf8) + [0x01] + Array(" 2]\(tail)".utf8),
      Array("[1,".utf8) + [0x01, 0x01] + Array("2]\(tail)".utf8),
      Array("[1,\n".utf8) + [0x00, 0x00] + Array("2]\(tail)".utf8),
      Array("[1,\n  \"caf".utf8) + [0xC3, 0xA9] + Array("\",\n  2]\(tail)".utf8),
      Array("[1,\n  ".utf8) + [0xC3, 0xA9] + Array(",\n  2]\(tail)".utf8),
      Array("{\n  \"a\\u0041\": 1,\n  \"b\": 2\n}\(tail)".utf8),
      Array("[\n  1,\n  \\ ,\n 2]\(tail)".utf8),
    ]
    for pad in [0, 1, 31, 62, 63, 64] {
      let spaces = Array(repeating: UInt8(0x20), count: pad)
      for (index, body) in bodies.enumerated() {
        Self.expectAgreement(spaces + body, "refused block \(index) pad \(pad)", chunks: [64, 100, 4096, .max])
      }
    }
  }

  // The signal's second bitmap test is a masking shift, so the bytes whose low six bits are a
  // whitespace or quote value (`I J M \` b`, and the same values with the high bit set) alias
  // into the signal after a whitespace byte. None is valid outside a string: the walk hands the
  // block back, and the ladder reports the byte the `blocks: false` copy reports.
  @Test
  func `Bytes that alias into the signal after whitespace report the same error`() {
    let tail = String(repeating: " ", count: 80)
    let aliases: [UInt8] = [
      0x49, 0x4A, 0x4D, 0x60, 0x62, 0x89, 0x8A, 0x8D, 0xA0, 0xA2, 0xC9, 0xCA, 0xCD, 0xE0, 0xE2,
    ]
    for alias in aliases {
      for whitespace: UInt8 in [0x20, 0x0A, 0x09, 0x0D] {
        let bodies: [[UInt8]] = [
          Array("[1,".utf8) + [whitespace, alias] + Array("2]\(tail)".utf8),
          Array("{\"a\":".utf8) + [whitespace, alias] + Array("}\(tail)".utf8),
          Array("[".utf8) + [whitespace, alias] + Array("]\(tail)".utf8),
          Array("[\n  1,".utf8) + [whitespace, alias] + Array("\n  2]\(tail)".utf8),
        ]
        for pad in [0, 1, 63, 64] {
          let spaces = Array(repeating: UInt8(0x20), count: pad)
          for (index, body) in bodies.enumerated() {
            Self.expectAgreement(
              spaces + body, "alias \(alias) after \(whitespace) body \(index) pad \(pad)",
              chunks: [64, 100, 4096, .max]
            )
          }
        }
      }
    }
  }

  // Every byte value written over every position of one block, in a document with each token kind
  // in reach of it. The x86-64 classifier leaves a byte that starts no token in `starts` rather
  // than declining its block, so the walk itself has to reject it where the ladder does.
  @Test(arguments: 0..<8)
  func `A wrong byte anywhere in a block reports the same error`(slice: Int) {
    let text =
      #"{"lead":  "0123456789012345678901234567890123456789012345678901" , "#
      + #""k": [12.5e3 , true,null ,"x\"y\u00e9" , {"n":-1 }, "é✓", 7]  , "z": {} ,"w": "tail"  }"#
    let document = Array(text.utf8) + Array(repeating: UInt8(0x20), count: 64)
    for byte in UInt8(slice * 32)...UInt8(slice * 32 + 31) {
      for position in 60..<136 {
        var bytes = document
        bytes[position] = byte
        Self.expectAgreement(
          bytes, "byte 0x\(String(byte, radix: 16)) at \(position)", chunks: [.max]
        )
      }
    }
  }

  // The depth cap, with the breaching bracket at every offset modulo the grid.
  @Test
  func `The depth cap reports the same byte at every chunking`() {
    for opens in [63, 64, 65, 70, 130] {
      for pad in [0, 1, 33, 64] {
        let document =
          Array(repeating: UInt8(0x20), count: pad)
          + Array(String(repeating: "[", count: opens).utf8)
          + Array(String(repeating: "]", count: opens).utf8)
        Self.expectAgreement(document, "opens \(opens) pad \(pad)", chunks: [64, 4096, .max])
      }
    }
  }

  // A skipping sink: the block path has to leave the walk at the open whose disposition was
  // `.skip`, with the same skip end depth the ladder would have recorded.
  private struct SkippingProbe: StreamParseSink {
    let skipFromDepth: Int
    var calls = [String]()
    private var depth = 0

    init(skipFromDepth: Int) { self.skipFromDepth = skipFromDepth }

    mutating func beginObject() -> StreamContainerDisposition {
      self.calls.append("{")
      self.depth &+= 1
      return self.depth >= self.skipFromDepth ? .skip : .stream
    }
    mutating func endObject() {
      self.calls.append("}")
      self.depth &-= 1
    }
    mutating func beginArray() -> StreamContainerDisposition {
      self.calls.append("[")
      self.depth &+= 1
      return self.depth >= self.skipFromDepth ? .skip : .stream
    }
    mutating func endArray() {
      self.calls.append("]")
      self.depth &-= 1
    }
    mutating func key(_ bytes: Span<UInt8>) { self.calls.append("key") }
    mutating func stringBegin() {}
    mutating func stringChunk(_ bytes: Span<UInt8>) {}
    mutating func stringEnd() { self.calls.append("str") }
    mutating func string(_ bytes: Span<UInt8>) { self.calls.append("string") }
    mutating func number(_ bytes: Span<UInt8>, info: NumberInfo) { self.calls.append("num") }
    mutating func boolean(_ value: Bool) { self.calls.append("bool") }
    mutating func null() { self.calls.append("null") }
    var streamFailure: StreamSinkFailure? { nil }
  }

  private static func runSkipping(
    _ bytes: [UInt8], chunk: Int, blocks: Bool, skipFromDepth: Int
  ) -> Outcome {
    var parser = JSONParser()
    parser.blockWalkEnabled = blocks
    var sink = SkippingProbe(skipFromDepth: skipFromDepth)
    var outcome = Outcome(calls: [], errorReason: nil, errorOffset: nil)
    do {
      try bytes.withUnsafeBufferPointer { input in
        var index = 0
        while index < input.count {
          let end = Swift.min(index &+ chunk, input.count)
          try parser.parse(UnsafeBufferPointer(rebasing: input[index..<end]), into: &sink)
          index = end
        }
      }
      try parser.finish(into: &sink)
    } catch let failure as JSONParsingError {
      outcome.errorReason = String(describing: failure.reason)
      outcome.errorOffset = failure.byteOffset
    } catch {
      outcome.errorReason = "unknown"
    }
    outcome.calls = sink.calls
    return outcome
  }

  // MARK: - Real documents

  @Test(
    arguments: [
      "canada", "citm_catalog", "github_events", "gsoc-2018", "llm_message", "mesh", "twitter",
      "twitterescaped", "twitterspaced",
    ]
  )
  func `Benchmark corpora parse identically on both paths`(name: String) throws {
    let bytes = try #require(streamBenchmarkCorpus(name))
    for chunk in [64, 100, 320, 4096, Int.max] {
      let expected = Self.run(bytes, chunk: chunk, blocks: false)
      // Agreement alone is not enough: a scalar oracle that fails agrees with a walk that fails
      // the same way, which is how both paths failing `twitter` at 4096 once passed here.
      #expect(expected.errorReason == nil, "\(name) chunk \(chunk) oracle failed at \(String(describing: expected.errorOffset))")
      let actual = Self.run(bytes, chunk: chunk, blocks: true)
      #expect(actual.errorReason == expected.errorReason, "\(name) chunk \(chunk)")
      #expect(actual.errorOffset == expected.errorOffset, "\(name) chunk \(chunk)")
      #expect(actual.calls.count == expected.calls.count, "\(name) chunk \(chunk)")
      if actual.calls != expected.calls {
        let first = zip(actual.calls, expected.calls).enumerated().first { $0.element.0 != $0.element.1 }
        Issue.record("\(name) chunk \(chunk) first difference at \(String(describing: first))")
      }
    }
  }

  // A skipping sink: the walk leaves the block at the open whose disposition was `.skip` and hands
  // the subtree to `consumeSkipRun` with the skip end depth the ladder would have recorded. Every
  // hand-written shape above, at every offset of the 64-byte grid, skipping from each depth in
  // turn; the ladder (blocks off) is the oracle -- the same calls, the matching close delivered at
  // the same byte, the same error reason at the same offset.
  @Test(arguments: Array(Self.documents.indices))
  func `A skipping sink agrees at every alignment`(index: Int) {
    let document = Self.documents[index]
    for pad in [0, 1, 13, 31, 32, 47, 60, 61, 62, 63, 64, 65] {
      let bytes = Array(repeating: UInt8(0x20), count: pad) + document.bytes
      for skipFromDepth in [1, 2, 3, 4] {
        for chunk in [64, 100, 127, 4096, Int.max] {
          let expected = Self.runSkipping(
            bytes, chunk: chunk, blocks: false, skipFromDepth: skipFromDepth
          )
          let actual = Self.runSkipping(
            bytes, chunk: chunk, blocks: true, skipFromDepth: skipFromDepth
          )
          if actual != expected {
            expectNoDifference(
              actual, expected,
              "\(document.name) pad \(pad) skip>=\(skipFromDepth) chunk \(chunk)"
            )
          }
        }
      }
    }
  }

  // The same, over whole corpora: a skipped subtree that outlives its block has to reach
  // `consumeSkipRun` in the state the ladder would have left it in, and these payloads hold
  // thousands of them.
  @Test(
    arguments: [
      "canada", "citm_catalog", "github_events", "gsoc-2018", "llm_message", "mesh", "twitter",
      "twitterescaped", "twitterspaced",
    ]
  )
  func `Benchmark corpora agree with a skipping sink`(name: String) throws {
    let bytes = try #require(streamBenchmarkCorpus(name))
    for skipFromDepth in [1, 2, 3] {
      for chunk in [320, 4096, Int.max] {
        let expected = Self.runSkipping(
          bytes, chunk: chunk, blocks: false, skipFromDepth: skipFromDepth
        )
        #expect(
          expected.errorReason == nil,
          "\(name) skip>=\(skipFromDepth) chunk \(chunk) oracle failed at \(String(describing: expected.errorOffset))"
        )
        let actual = Self.runSkipping(
          bytes, chunk: chunk, blocks: true, skipFromDepth: skipFromDepth
        )
        #expect(
          actual.errorReason == expected.errorReason,
          "\(name) skip>=\(skipFromDepth) chunk \(chunk)"
        )
        #expect(
          actual.errorOffset == expected.errorOffset,
          "\(name) skip>=\(skipFromDepth) chunk \(chunk)"
        )
        #expect(
          actual.calls.count == expected.calls.count,
          "\(name) skip>=\(skipFromDepth) chunk \(chunk)"
        )
        if actual.calls != expected.calls {
          let first = zip(actual.calls, expected.calls).enumerated()
            .first { $0.element.0 != $0.element.1 }
          Issue.record(
            "\(name) skip>=\(skipFromDepth) chunk \(chunk) at \(String(describing: first))"
          )
        }
      }
    }
  }

  // MARK: - Shape changes

  // A stream that changes shape under one parser: compact numbers (nothing for the walk, so the
  // ladder never signals), then pretty-printed objects (indentation and strings, so it does at
  // every member), then Python-style separators (`", "`: strings bring the walk in, bare numbers
  // send the block back), then compact numbers again. Entry and exit are functions of the bytes
  // at the cursor, so the hand-offs land wherever the shapes meet; the sink must not be able to
  // tell where that was.
  private static let shapeShiftingDocument: [UInt8] = {
    var text = "["
    for index in 0..<700 { text += "\(1_000_000 &+ index)," }
    for index in 0..<400 {
      text += "\n  {\n    \"id\": \(index),\n    \"name\": \"element \(index)\",\n"
      text += "    \"tags\": [ \"alpha\", \"beta\" ],\n    \"ok\": true\n  },"
    }
    for index in 0..<400 {
      text += " {\"id\": \(index), \"name\": \"element \(index)\", \"v\": [1.5, 2.5, \(index)]},"
    }
    for index in 0..<400 { text += " \(index).25, -\(index)e3, \(index)," }
    for index in 0..<900 { text += "\(2_000_000 &+ index)," }
    return Array((text + "0]").utf8)
  }()

  @Test(arguments: [64, 100, 4096, 16_384, Int.max])
  func `A stream that changes shape agrees with the ladder`(chunk: Int) {
    let bytes = Self.shapeShiftingDocument
    let expected = Self.run(bytes, chunk: chunk, blocks: false)
    #expect(expected.errorReason == nil)
    let actual = Self.run(bytes, chunk: chunk, blocks: true)
    #expect(actual == expected, "chunk \(chunk)")
  }

  @Test(arguments: ["64KB", "512KB", "DeepNested64"])
  func `Test fixtures parse identically on both paths`(name: String) throws {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: "json"))
    let bytes = Array(try Data(contentsOf: url))
    for chunk in [64, 100, 4096, Int.max] {
      let expected = Self.run(bytes, chunk: chunk, blocks: false)
      let actual = Self.run(bytes, chunk: chunk, blocks: true)
      #expect(actual == expected, "\(name) chunk \(chunk)")
    }
  }
}
