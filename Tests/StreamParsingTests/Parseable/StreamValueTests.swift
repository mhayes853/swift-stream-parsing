import CustomDump
import Foundation
import Testing

import StreamParsing
import StreamParsingCore

@StreamParseable
struct ValueToolCall: Equatable {
  var name: String
  var arguments: StreamValue
}

@StreamParseable(partialMembers: .initialValue)
struct ValueEnvelope: Equatable {
  var id: Int
  var payload: StreamValue
}

@StreamParseable
struct ValueCollections: Equatable {
  var items: [StreamValue]
  var lookup: [String: StreamValue]
}

@StreamParseable
struct ValueBox<Content: StreamParseable & Equatable>: Equatable {
  var content: Content
}

extension ValueToolCall.Partial: Equatable {}

// The value a stream holds after `prefix`, fed whole and then one byte at a time. Both are returned
// because they take different routes through the sink: a whole feed never writes an open container
// back, and a byte feed does it after every byte.
private func values(afterPrefix prefix: String) throws -> (whole: StreamValue, byteFed: StreamValue) {
  var whole = PartialsStream<StreamValue>(from: .json())
  try whole.next(Array(prefix.utf8))
  var byteFed = PartialsStream<StreamValue>(from: .json())
  for byte in Array(prefix.utf8) { try byteFed.next(byte) }
  return (whole.current, byteFed.current)
}

@Suite
struct `StreamValue tests` {
  // MARK: - Whole documents

  // Each scalar is its own document, so this is the root route: no frame is ever pushed.
  @Test(arguments: [
    ("null", StreamValue.null),
    ("true", .bool(true)),
    ("false", .bool(false)),
    ("42", .int(42)),
    ("-7", .int(-7)),
    ("-0", .int(0)),
    ("1.5", .double(1.5)),
    ("1.0", .double(1)),
    ("1e3", .double(1000)),
    ("-2.5E-1", .double(-0.25)),
    (#""hi""#, .string("hi")),
    (#""""#, .string("")),
    (#""a\nbé""#, .string("a\nbé")),
    ("[]", .array([])),
    ("{}", .object([:])),
  ] as [(String, StreamValue)])
  func `A document of one value parses to its case`(json: String, expected: StreamValue) throws {
    expectNoDifference(try json.utf8.parse(StreamValue.self, from: .json()), expected)
  }

  // An integer is `.int` exactly when it fits `Int`; one digit past `Int.max` is the nearest
  // `Double`, and so is anything written with more than nineteen digits.
  @Test
  func `An integer too large for Int is a rounded double`() throws {
    expectNoDifference(
      try "9223372036854775807".utf8.parse(StreamValue.self, from: .json()), .int(Int.max)
    )
    expectNoDifference(
      try "-9223372036854775808".utf8.parse(StreamValue.self, from: .json()), .int(Int.min)
    )
    expectNoDifference(
      try "9223372036854775808".utf8.parse(StreamValue.self, from: .json()),
      .double(9_223_372_036_854_775_808)
    )
    expectNoDifference(
      try "123456789012345678901234567890".utf8.parse(StreamValue.self, from: .json()),
      .double(1.2345678901234568e29)
    )
  }

  // A number no `Double` holds is the one token a `StreamValue` refuses.
  @Test
  func `A number out of Double's range is rejected`() {
    #expect(streamFailureReason("1e999", as: StreamValue.self) == .typeMismatch)
    #expect(streamFailureReason("[1, 1e999]", as: StreamValue.self) == .typeMismatch)
  }

  @Test
  func `Nested containers of every kind parse to the same literal`() throws {
    let json = #"""
      {"id": 7, "tags": ["a", "b"], "geo": {"lat": 1.5, "lon": -2},
       "ok": true, "none": null, "nested": [[1, [2]], {"k": []}, {}], "text": "héllo \"q\""}
      """#
    let expected: StreamValue = [
      "id": 7,
      "tags": ["a", "b"],
      "geo": ["lat": 1.5, "lon": -2],
      "ok": true,
      "none": nil,
      "nested": [[1, [2]], ["k": []], [:]],
      "text": "héllo \"q\"",
    ]
    expectNoDifference(try json.utf8.parse(StreamValue.self, from: .json()), expected)
  }

  // An array that has held only numbers widens its first block where it would have sealed it, so
  // each count is one side of a block boundary before or after that. The second document ends the
  // run of numbers with a string at the same position and carries on, which is the array that
  // widened and then has to seal a block holding something that needs destroying.
  @Test(arguments: [1, 31, 32, 33, 127, 128, 129, 300])
  func `A long array of numbers keeps every element in order`(count: Int) throws {
    let numbers = (0..<count).map { StreamValue.int($0) }
    let json = "[" + (0..<count).map(String.init).joined(separator: ",") + "]"
    expectNoDifference(
      try json.utf8.parse(StreamValue.self, from: .json()), .array(StreamArray(numbers))
    )

    let mixed = numbers + ["text"] + numbers.map { .double(Double($0.intValue ?? 0) + 0.5) }
    let mixedJSON =
      "[" + (0..<count).map(String.init).joined(separator: ",") + #","text","#
      + (0..<count).map { "\($0).5" }.joined(separator: ",") + "]"
    expectNoDifference(
      try mixedJSON.utf8.parse(StreamValue.self, from: .json()), .array(StreamArray(mixed))
    )
    var chunked = PartialsStream<StreamValue>(from: .json())
    let bytes = Array(mixedJSON.utf8)
    var held = [(rendering: String, value: StreamValue)]()
    for start in stride(from: 0, to: bytes.count, by: 7) {
      try chunked.next(bytes[start..<Swift.min(start + 7, bytes.count)])
      let state = chunked.current
      held.append((String(describing: state), state))
    }
    let finished = try chunked.finish()
    expectNoDifference(finished, .array(StreamArray(mixed)))
    for (index, state) in held.enumerated() where String(describing: state.value) != state.rendering {
      Issue.record("the state taken after chunk \(index) changed after the fact")
      return
    }
  }

  // MARK: - Mid-stream

  // What a reader sees at each prefix, which is the type's contract: a key with no value yet is
  // `null`, a number appears when its token ends, a string shows the bytes so far.
  @Test(arguments: [
    ("{", StreamValue.object([:])),
    (#"{"a":"#, ["a": nil]),
    (#"{"a":["#, ["a": []]),
    (#"{"a":[1"#, ["a": []]),
    (#"{"a":[1,"#, ["a": [1]]),
    (#"{"a":[1,"hi"#, ["a": [1, "hi"]]),
    (#"{"a":[1,"hi"],"b":{"c":tr"#, ["a": [1, "hi"], "b": ["c": nil]]),
    (#"{"a":[1,"hi"],"b":{"c":true}"#, ["a": [1, "hi"], "b": ["c": true]]),
    ("[[[", [[[]]]),
    (#"[[["x"#, [[["x"]]]),
    (#""par"#, "par"),
  ] as [(String, StreamValue)])
  func `A prefix reads as the document so far`(prefix: String, expected: StreamValue) throws {
    let (whole, byteFed) = try values(afterPrefix: prefix)
    expectNoDifference(whole, expected)
    expectNoDifference(byteFed, expected)
  }

  // Every split point of a document that has each token kind at more than one depth, escapes and
  // multi-byte text included: the open containers are written back at each boundary and resumed.
  @Test
  func `Every chunk boundary produces the same value`() throws {
    try expectChunkBoundaryEquivalence(
      #"{"a":[1,-2.5,"s\néé",true,null,{"b":[[],{}]}],"c":"tail","d":{"e":{"f":[1e3]}}}"#,
      as: StreamValue.self
    )
    try expectChunkBoundaryEquivalence(#"[[1,[2,[3,[4,"deep"]]]],"after"]"#, as: StreamValue.self)
    try expectChunkBoundaryEquivalence(#""just a string, long enough to leave the inline bytes of a StreamString and spill into a block""#, as: StreamValue.self)
  }

  // A state taken mid-parse must not change as the parse continues. An open container is copied
  // into the value at the end of every call and keeps being written beside it, so this is the
  // test that the copy and the container do not share anything a later write touches.
  @Test
  func `A state taken mid-stream does not change afterwards`() throws {
    let long = String(repeating: "abcdefghij", count: 30)
    let json =
      #"{"list":[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,"#
      + #"31,32,33,34,35,36,37,38,39,40],"text":"\#(long)","objects":[{"a":"x","b":[true]},"#
      + #"{"a":"y","b":[false,null]}],"k1":1,"k2":2,"k3":3,"k4":4,"k5":5,"k6":6,"k7":7,"k8":8,"#
      + #""k9":9,"k10":10}"#
    var stream = PartialsStream<StreamValue>(from: .json())
    var kept = [(rendering: String, value: StreamValue)]()
    for byte in Array(json.utf8) {
      try stream.next(byte)
      let snapshot = stream.current
      kept.append((String(describing: snapshot), snapshot))
    }
    let finished = try stream.finish()
    for (offset, state) in kept.enumerated() where String(describing: state.value) != state.rendering {
      Issue.record("the state taken after byte \(offset) changed after the fact")
      return
    }
    expectNoDifference(finished, try json.utf8.parse(StreamValue.self, from: .json()))
  }

  // The write-back is the sink's and the parser's between them, not the stream's: a sink fed by
  // the parser directly has to read the same value after every call that a stream reads.
  @Test
  func `A sink fed without a stream reads the same states`() throws {
    let json =
      #"{"a":[1,"two",{"b":[true,null]}],"c":"a string long enough to leave the inline bytes "#
      + #"of a StreamString and spill into a block","d":{"e":2.5}}"#
    let bytes = Array(json.utf8)
    var value = StreamValue.null
    var states = [StreamValue]()
    try withUnsafeMutablePointer(to: &value) { pointer in
      var parser = JSONParser()
      var sink = PartialSink(root: pointer)
      for byte in bytes {
        try parser.parse(byte: byte, into: &sink)
        states.append(pointer.pointee)
      }
      try parser.finish(into: &sink)
    }
    var stream = PartialsStream<StreamValue>(from: .json())
    for (offset, byte) in bytes.enumerated() {
      try stream.next(byte)
      guard stream.current == states[offset] else {
        Issue.record("the states differ after byte \(offset)")
        return
      }
    }
    let finished = try stream.finish()
    expectNoDifference(value, finished)
    expectNoDifference(states.last, finished)
  }

  // MARK: - Repeated keys

  // A typed container resumes on a repeated key; a `StreamValue` is whatever arrived last.
  @Test
  func `A repeated key keeps the last value`() throws {
    let cases: [(String, StreamValue)] = [
      (#"{"a":[1],"a":[2]}"#, ["a": [2]]),
      (#"{"a":"x","a":"y"}"#, ["a": "y"]),
      (#"{"a":{"k":1},"a":2}"#, ["a": 2]),
      (#"{"a":1,"a":{"k":[1]}}"#, ["a": ["k": [1]]]),
    ]
    for (json, expected) in cases {
      expectNoDifference(try json.utf8.parse(StreamValue.self, from: .json()), expected)
      try expectChunkBoundaryEquivalence(json, as: StreamValue.self)
    }
  }

  // MARK: - Repeated shapes

  // An object adopts the key list of an earlier object with the same first key and shares its
  // storage, so each of these is a way the two can then differ: not at all, shorter, longer,
  // diverging part way, two variants alternating, a key repeated inside the adopted list, and wide
  // enough to carry a slot table. The expected values are literals, which never share anything.
  @Test(arguments: [
    (
      #"[{"a":1,"b":2,"c":3},{"a":4,"b":5,"c":6},{"a":7,"b":8,"c":9}]"#,
      [["a": 1, "b": 2, "c": 3], ["a": 4, "b": 5, "c": 6], ["a": 7, "b": 8, "c": 9]]
    ),
    (#"[{"a":1,"b":2,"c":3},{"a":4},{"a":5,"b":6}]"#, [["a": 1, "b": 2, "c": 3], ["a": 4], ["a": 5, "b": 6]]),
    (#"[{"a":1},{"a":2,"b":3},{"a":4,"b":5,"c":6}]"#, [["a": 1], ["a": 2, "b": 3], ["a": 4, "b": 5, "c": 6]]),
    (
      #"[{"a":1,"b":2,"c":3},{"a":4,"x":5,"c":6},{"a":7,"b":8,"c":9}]"#,
      [["a": 1, "b": 2, "c": 3], ["a": 4, "x": 5, "c": 6], ["a": 7, "b": 8, "c": 9]]
    ),
    (
      #"[{"t":"text","text":"x"},{"t":"tool","id":1,"in":{}},{"t":"text","text":"y"},{"t":"tool","id":2,"in":{"k":[]}},{"t":"text","text":"z"}]"#,
      [
        ["t": "text", "text": "x"], ["t": "tool", "id": 1, "in": [:]], ["t": "text", "text": "y"],
        ["t": "tool", "id": 2, "in": ["k": []]], ["t": "text", "text": "z"],
      ]
    ),
    (
      #"[{"a":1,"b":2},{"a":3,"a":4,"b":5},{"a":6,"b":7,"a":8},{"a":9,"b":10,"b":11}]"#,
      [["a": 1, "b": 2], ["a": 4, "b": 5], ["a": 8, "b": 7], ["a": 9, "b": 11]]
    ),
    (
      #"[{"k0":0,"k1":1,"k2":2,"k3":3,"k4":4,"k5":5,"k6":6,"k7":7,"k8":8,"k9":9,"k10":10,"k11":11},"#
        + #"{"k0":0,"k1":1,"k2":2,"k3":3,"k4":4},"#
        + #"{"k0":0,"k1":1,"k2":2,"k3":3,"k4":4,"k5":5,"k6":6,"k7":7,"k8":8,"k9":9,"k10":10,"k11":11,"k12":12},"#
        + #"{"k0":0,"k1":1,"k2":2,"k3":3,"k4":4,"k5":5,"k6":6,"k7":7,"k8":8,"k9":9,"zz":10,"k11":11}]"#,
      [
        [
          "k0": 0, "k1": 1, "k2": 2, "k3": 3, "k4": 4, "k5": 5, "k6": 6, "k7": 7, "k8": 8, "k9": 9,
          "k10": 10, "k11": 11,
        ],
        ["k0": 0, "k1": 1, "k2": 2, "k3": 3, "k4": 4],
        [
          "k0": 0, "k1": 1, "k2": 2, "k3": 3, "k4": 4, "k5": 5, "k6": 6, "k7": 7, "k8": 8, "k9": 9,
          "k10": 10, "k11": 11, "k12": 12,
        ],
        [
          "k0": 0, "k1": 1, "k2": 2, "k3": 3, "k4": 4, "k5": 5, "k6": 6, "k7": 7, "k8": 8, "k9": 9,
          "zz": 10, "k11": 11,
        ],
      ]
    ),
    (
      #"{"p":{"id":1,"q":{"id":2,"n":"x"},"z":true},"r":{"id":3,"q":{"id":4,"n":"y"},"z":false}}"#,
      [
        "p": ["id": 1, "q": ["id": 2, "n": "x"], "z": true],
        "r": ["id": 3, "q": ["id": 4, "n": "y"], "z": false],
      ]
    ),
  ] as [(String, StreamValue)])
  func `Objects that repeat a key list parse to the same value as ones that do not`(
    json: String, expected: StreamValue
  ) throws {
    expectNoDifference(try json.utf8.parse(StreamValue.self, from: .json()), expected)
    try expectChunkBoundaryEquivalence(json, as: StreamValue.self)
  }

  // The second object holds a prefix of the first one's key list. The keys past the prefix are in
  // the storage they share and must not be readable through it: not counted, not iterated, not
  // found by key -- with and without a slot table, which indexes the whole list.
  @Test(arguments: [3, 12])
  func `An object shorter than the list it adopted has only its own keys`(width: Int) throws {
    let keys = (0..<width).map { "key\($0)" }
    let full = "{" + keys.enumerated().map { #""\#($1)":\#($0)"# }.joined(separator: ",") + "}"
    let json = "[\(full),{\"key0\":100,\"key1\":101}]"
    let parsed = try json.utf8.parse(StreamValue.self, from: .json())
    let short = try #require(parsed[1]?.objectValue)
    expectNoDifference(short.count, 2)
    expectNoDifference(short.keys, ["key0", "key1"])
    expectNoDifference(short.values, [100, 101])
    expectNoDifference(short["key1"], 101)
    for absent in keys.dropFirst(2) { #expect(short[absent] == nil, "\(absent) was found") }
    expectNoDifference(short, ["key0": 100, "key1": 101])
    #expect(short != parsed[0]?.objectValue)
    #expect(short.hashValue == (["key0": 100, "key1": 101] as StreamDictionary<StreamValue>).hashValue)
  }

  // Writing to an object that shares its key list must not reach the object it shares it with,
  // whichever of the two is written and whether the key is new, present, or one of the shared
  // list's keys this object does not have.
  @Test
  func `Writing to an object that shares a key list leaves the other alone`() throws {
    let json = #"[{"a":1,"b":2,"c":3},{"a":4,"b":5,"c":6},{"a":7}]"#
    let parsed = try json.utf8.parse(StreamValue.self, from: .json())
    var first = try #require(parsed[0]?.objectValue)
    var second = try #require(parsed[1]?.objectValue)
    var short = try #require(parsed[2]?.objectValue)

    first["z"] = 9
    second["b"] = 50
    short["c"] = 70
    short["new"] = 71
    short.reserveCapacity(64)

    expectNoDifference(first, ["a": 1, "b": 2, "c": 3, "z": 9])
    expectNoDifference(second, ["a": 4, "b": 50, "c": 6])
    expectNoDifference(short, ["a": 7, "c": 70, "new": 71])
    expectNoDifference(
      parsed, [["a": 1, "b": 2, "c": 3], ["a": 4, "b": 5, "c": 6], ["a": 7]]
    )
  }

  // Keys are bytes. A key that is canonically equivalent to the predicted one but spelled with
  // different bytes is a different key, and must be stored as it arrived.
  @Test
  func `A key equivalent to the predicted one but spelled differently is its own key`() throws {
    let json = "[{\"a\":1,\"\u{E9}\":2},{\"a\":3,\"e\u{301}\":4},{\"a\":5,\"\u{E9}\":6}]"
    let parsed = try json.utf8.parse(StreamValue.self, from: .json())
    let spellings = try (0..<3).map { index in
      Array(try #require(parsed[index]?.objectValue).keys[1].utf8)
    }
    expectNoDifference(spellings, [[0xC3, 0xA9], [0x65, 0xCC, 0x81], [0xC3, 0xA9]])
    expectNoDifference(try #require(parsed[1]?.objectValue)["e\u{301}"], 4)
    #expect(try #require(parsed[1]?.objectValue)["\u{E9}"] == nil)
  }

  // Every state on the way through objects that share a key list, against a stream fed the same
  // prefix whole: an object mid-way through an adopted list is copied into the value at the end of
  // each call, and the copy has to stay what it was while the list goes on being matched.
  @Test
  func `A state taken while a key list is being matched does not change afterwards`() throws {
    let json =
      #"{"rows":[{"id":1,"name":"a","tags":["x"],"geo":{"lat":1.5,"lon":2}},"#
      + #"{"id":2,"name":"b","tags":[],"geo":{"lat":3,"lon":4.5}},{"id":3,"name":"c"},"#
      + #"{"id":4,"other":true,"geo":{"lat":5,"lon":6}}]}"#
    var stream = PartialsStream<StreamValue>(from: .json())
    var kept = [(rendering: String, value: StreamValue)]()
    let bytes = Array(json.utf8)
    for (offset, byte) in bytes.enumerated() {
      try stream.next(byte)
      let snapshot = stream.current
      kept.append((String(describing: snapshot), snapshot))
      let (whole, _) = try values(afterPrefix: String(decoding: bytes[...offset], as: UTF8.self))
      guard snapshot == whole else {
        Issue.record("the byte-fed state differs from the whole-fed one after byte \(offset)")
        return
      }
    }
    let finished = try stream.finish()
    for (offset, state) in kept.enumerated() where String(describing: state.value) != state.rendering {
      Issue.record("the state taken after byte \(offset) changed after the fact")
      return
    }
    expectNoDifference(finished, try json.utf8.parse(StreamValue.self, from: .json()))
  }

  // The key lists outlive the document: a reused stream starts the next one with the last one's
  // shapes, including after a reset mid-object, and must read it no differently for that.
  @Test
  func `A reused stream parses objects it has seen the shape of`() throws {
    let first = #"[{"id":1,"name":"a","on":true},{"id":2,"name":"b","on":false}]"#
    let second = #"[{"id":3,"name":"c"},{"id":4,"on":null,"name":"d"},{"id":5,"name":"e","on":true,"x":[]}]"#
    var stream = PartialsStream<StreamValue>(from: .json())
    try stream.next(Array(first.utf8))
    let firstValue = try stream.finishAndReset(to: .null)
    expectNoDifference(
      firstValue, [["id": 1, "name": "a", "on": true], ["id": 2, "name": "b", "on": false]]
    )
    try stream.next(Array(#"[{"id":9,"name":"#.utf8))
    stream.reset()
    try stream.next(Array(second.utf8))
    let secondValue = try stream.finish()
    expectNoDifference(
      secondValue,
      [
        ["id": 3, "name": "c"], ["id": 4, "on": nil, "name": "d"],
        ["id": 5, "name": "e", "on": true, "x": []],
      ]
    )
  }

  // The typed containers of values take the same route as a value's own.
  @Test
  func `Typed containers of values share key lists like a value's own`() throws {
    let json =
      #"{"items":[{"a":1,"b":[2]},{"a":3,"b":[]},{"a":4}],"#
      + #""lookup":{"x":{"a":1,"b":2},"y":{"a":3,"c":4},"z":{"a":5,"b":6}}}"#
    let parsed = try json.utf8.parse(ValueCollections.self, from: .json())
    expectNoDifference(parsed.items, [["a": 1, "b": [2]], ["a": 3, "b": []], ["a": 4]])
    expectNoDifference(
      parsed.lookup,
      ["x": ["a": 1, "b": 2], "y": ["a": 3, "c": 4], "z": ["a": 5, "b": 6]]
    )
    try expectChunkBoundaryEquivalence(json, as: ValueCollections.self)
  }

  // MARK: - Depth, failure and reuse

  // The cells an open container lives in are indexed by frame depth, so the deepest legal
  // document uses the last one, and one level deeper must fail without opening anything.
  @Test
  func `The deepest legal nesting parses and one level deeper is rejected`() throws {
    let depth = 64
    let legal = String(repeating: "[", count: depth) + String(repeating: "]", count: depth)
    var expected = StreamValue.array([])
    for _ in 1..<depth { expected = .array([expected]) }
    expectNoDifference(try legal.utf8.parse(StreamValue.self, from: .json()), expected)

    let tooDeep = String(repeating: "[", count: depth + 1) + String(repeating: "]", count: depth + 1)
    #expect(throws: JSONParsingError.self) {
      try tooDeep.utf8.parse(StreamValue.self, from: .json())
    }
    let mixed = String(repeating: #"{"k":["#, count: depth / 2)
    let (whole, byteFed) = try values(afterPrefix: mixed)
    expectNoDifference(whole, byteFed)
  }

  // A document abandoned with containers open, then the same stream reused: the open containers
  // are dropped by `reset`, and the cells are reused by the next document.
  @Test
  func `A stream reset mid-document parses the next one cleanly`() throws {
    var stream = PartialsStream<StreamValue>(from: .json())
    try stream.next(Array(#"{"a":[1,{"b":["x","#.utf8))
    stream.reset()
    try stream.next(Array(#"[{"c":2}]"#.utf8))
    let finished = try stream.finish()
    expectNoDifference(finished, [["c": 2]])
  }

  // A grammar error inside open containers leaves them to the sink's teardown.
  @Test
  func `A malformed document inside open containers fails without leaking its partial`() {
    func fails(_ json: String) -> Bool {
      do {
        var stream = PartialsStream<StreamValue>(from: .json())
        try stream.next(Array(json.utf8))
        _ = try stream.finish()
        return false
      } catch {
        return true
      }
    }
    for json in [#"{"a":[1,{"b":[tru}"#, #"[[["x",]]]"#, #"{"a":{"b":{"c":"#] {
      #expect(fails(json), "\(json) was accepted")
    }
  }

  // MARK: - Members

  @Test
  func `A member takes every shape of value`() throws {
    let cases: [(String, StreamValue)] = [
      (#"{"name":"f","arguments":{"city":"Paris","days":[1,2]}}"#, ["city": "Paris", "days": [1, 2]]),
      (#"{"name":"f","arguments":[1,"two",null]}"#, [1, "two", nil]),
      (#"{"name":"f","arguments":"text"}"#, "text"),
      (#"{"name":"f","arguments":3}"#, 3),
      (#"{"name":"f","arguments":2.5}"#, 2.5),
      (#"{"name":"f","arguments":false}"#, false),
      (#"{"arguments":{"a":{"b":{}}},"name":"f"}"#, ["a": ["b": [:]]]),
    ]
    for (json, arguments) in cases {
      expectNoDifference(
        try json.utf8.parse(ValueToolCall.self, from: .json()),
        ValueToolCall(name: "f", arguments: arguments)
      )
      try expectChunkBoundaryEquivalence(json, as: ValueToolCall.self)
    }
  }

  // The optional member the default partial gives it: a `null` clears it to `nil`, where the
  // value itself, anywhere it is not optional, reads `.null`.
  @Test
  func `A null clears an optional member and is a case everywhere else`() throws {
    var cleared = PartialsStream<ValueToolCall>(from: .json())
    try cleared.next(Array(#"{"name":"f","arguments":null}"#.utf8))
    expectNoDifference(cleared.current, ValueToolCall.Partial(name: "f", arguments: nil))

    var replaced = PartialsStream<ValueToolCall>(from: .json())
    try replaced.next(Array(#"{"arguments":[1],"arguments":null}"#.utf8))
    expectNoDifference(replaced.current, ValueToolCall.Partial(name: nil, arguments: nil))

    expectNoDifference(
      try #"{"id":1,"payload":null}"#.utf8.parse(ValueEnvelope.self, from: .json()),
      ValueEnvelope(id: 1, payload: .null)
    )
    expectNoDifference(
      try #"{"id":1,"payload":[null,{"a":null}]}"#.utf8.parse(ValueEnvelope.self, from: .json()),
      ValueEnvelope(id: 1, payload: [nil, ["a": nil]])
    )
  }

  @Test
  func `A member streams like the value does`() throws {
    var stream = PartialsStream<ValueToolCall>(from: .json())
    for byte in Array(#"{"name":"f","arguments":{"city":"Par"#.utf8) { try stream.next(byte) }
    expectNoDifference(stream.current, ValueToolCall.Partial(name: "f", arguments: ["city": "Par"]))
    for byte in Array(#"is","n":["#.utf8) { try stream.next(byte) }
    expectNoDifference(
      stream.current, ValueToolCall.Partial(name: "f", arguments: ["city": "Paris", "n": []])
    )
  }

  @Test
  func `An initialised member takes every shape of value`() throws {
    let json = #"{"payload":{"k":[1,{"z":"s"}]},"id":9}"#
    expectNoDifference(
      try json.utf8.parse(ValueEnvelope.self, from: .json()),
      ValueEnvelope(id: 9, payload: ["k": [1, ["z": "s"]]])
    )
    try expectChunkBoundaryEquivalence(json, as: ValueEnvelope.self)
  }

  // Elements and dictionary values of a typed container: the slot is the container's own open
  // element, so the value is written back into storage that is not a `StreamValue`'s.
  @Test
  func `Typed arrays and dictionaries hold values of mixed shape`() throws {
    let json = #"{"items":[1,"two",[3],{"four":4},null],"lookup":{"a":[1],"b":{"c":"d"},"e":5}}"#
    expectNoDifference(
      try json.utf8.parse(ValueCollections.self, from: .json()),
      ValueCollections(
        items: [1, "two", [3], ["four": 4], nil],
        lookup: ["a": [1], "b": ["c": "d"], "e": 5]
      )
    )
    try expectChunkBoundaryEquivalence(json, as: ValueCollections.self)
    try expectChunkBoundaryEquivalence(#"[[1],{"a":[2]},"s"]"#, as: [StreamValue].self)
    try expectChunkBoundaryEquivalence(#"{"x":[1,{"y":null}]}"#, as: [String: StreamValue].self)
  }

  // A generic member is routed without the macro seeing its type, through the delegated schema.
  @Test
  func `A generic member bound to StreamValue takes every shape of value`() throws {
    let json = #"{"content":{"a":[1,"b"]}}"#
    expectNoDifference(
      try json.utf8.parse(ValueBox<StreamValue>.self, from: .json()),
      ValueBox(content: ["a": [1, "b"]])
    )
    try expectChunkBoundaryEquivalence(json, as: ValueBox<StreamValue>.self)
    expectNoDifference(
      try #"{"content":7}"#.utf8.parse(ValueBox<StreamValue>.self, from: .json()),
      ValueBox(content: 7)
    )
  }

  @Test
  func `An optional value is nil for null and the value otherwise`() throws {
    expectNoDifference(try "null".utf8.parse(StreamValue?.self, from: .json()), nil)
    expectNoDifference(try #"{"a":[1]}"#.utf8.parse(StreamValue?.self, from: .json()), ["a": [1]])
    expectNoDifference(
      try #"[1,null,[2]]"#.utf8.parse([StreamValue?].self, from: .json()), [1, nil, [2]]
    )
    try expectChunkBoundaryEquivalence(#"{"a":[1,{"b":null}]}"#, as: StreamValue?.self)
  }

  // A schema that is not a `StreamValue`'s still refuses a container it cannot hold: the branch
  // that now opens one is the branch that reported this.
  @Test
  func `Other destinations still reject a container they cannot hold`() {
    #expect(streamFailureReason("[1]", as: Int.self) == .typeMismatch)
    #expect(streamFailureReason(#"{"a":1}"#, as: StreamString.self) == .typeMismatch)
    #expect(streamFailureReason(#"[[1]]"#, as: StreamArray<Int>.self) == .typeMismatch)
    #expect(streamFailureReason(#"{"name":[1]}"#, as: ValueToolCall.Partial.self) == .typeMismatch)
  }

  // MARK: - Reading

  @Test
  func `Subscripts and accessors read one case and answer nil for the rest`() {
    let value: StreamValue = ["user": ["id": 12, "score": 1.5, "name": "ada"], "tags": ["a", true]]
    #expect(value["user"]?["id"]?.intValue == 12)
    #expect(value["user"]?["id"]?.doubleValue == 12)
    #expect(value["user"]?["score"]?.doubleValue == 1.5)
    #expect(value["user"]?["score"]?.intValue == nil)
    #expect(value["user"]?["name"]?.stringValue == "ada")
    #expect(value["tags"]?[1]?.boolValue == true)
    #expect(value["tags"]?[2] == nil)
    #expect(value["tags"]?[-1] == nil)
    #expect(value["tags"]?["a"] == nil)
    #expect(value["missing"] == nil)
    #expect(value[0] == nil)
    #expect(value["tags"]?.arrayValue?.count == 2)
    #expect(value["user"]?.objectValue?.keys == ["id", "score", "name"])
    #expect(value.isNull == false)
    #expect(StreamValue.null.isNull)
    #expect(StreamValue.int(1) != StreamValue.double(1))
  }

  @Test
  func `A value round-trips through Codable as the JSON it stands for`() throws {
    let value: StreamValue = ["a": [1, 2.5, "s", true, nil], "b": ["c": [:]]]
    // Sorted, so the parse below reads the members in the order the literal declares them:
    // object equality is order sensitive, and `JSONEncoder`'s default order is not stable.
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    let data = try encoder.encode(value)
    expectNoDifference(try JSONDecoder().decode(StreamValue.self, from: data), value)
    expectNoDifference(try Array(data).parse(StreamValue.self, from: .json()), value)
  }

  @Test
  func `The description follows the document's layout`() {
    let value: StreamValue = ["a": [1, 2.5, "s", true, nil], "b": [:]]
    #expect(value.description == #"{"a": [1, 2.5, "s", true, null], "b": {}}"#)
  }
}
