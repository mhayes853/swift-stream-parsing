import CustomDump
import Testing

import StreamParsing
import StreamParsingCore

@StreamParseable
struct ReentryInner: Equatable {
  var a: Int = 0
  var b: Int = 0
}

@StreamParseable
struct ReentryModel: Equatable {
  var values: [Int] = []
  var nested: ReentryInner = ReentryInner()
  var counts: [String: Int] = [:]
  var name: String = ""
}

extension ReentryInner.Partial: Equatable {}

// JSON allows a key to repeat. `enterField` materialises a container only when absent and never
// resets one, so **the second occurrence resumes the container the first one built** in every
// position, unlike a repeated scalar number, which overwrites.
@Suite
struct `Container re-entry tests` {
  private func parse<Root: StreamPartial>(
    _ json: String, as type: Root.Type, chunk: Int = .max
  ) throws -> Root {
    var value = Root.streamInitialValue()
    try parsePartial(json, into: &value, chunk: chunk)
    return value
  }

  private func failure<Root: StreamPartial>(
    _ json: String, as type: Root.Type, chunk: Int = .max
  ) -> StreamSinkFailure.Reason? {
    streamFailureReason(json, as: type, chunk: chunk)
  }

  // MARK: - Scalars, which are not one rule either

  // A repeated string **concatenates**, because a second occurrence is indistinguishable from a
  // second chunk of the first; a repeated number replaces, because applying one assigns.
  //
  // Recorded rather than endorsed: nothing chose either answer deliberately, and `"firstsecond"` is
  // the kind of thing a caller would report as a bug.
  @Test(arguments: [Int.max, 7, 1])
  func `A repeated string field concatenates`(chunk: Int) throws {
    let model = try self.parse(
      #"{"name":"first","name":"second"}"#, as: ReentryModel.Partial.self, chunk: chunk
    )
    expectNoDifference(model.name, "firstsecond")
  }

  @Test(arguments: [Int.max, 7, 1])
  func `A repeated number field replaces`(chunk: Int) throws {
    let inner = try self.parse(#"{"a":1,"a":2}"#, as: ReentryInner.Partial.self, chunk: chunk)
    expectNoDifference(inner.a, 2)
  }

  @Test(arguments: [Int.max, 7, 1])
  func `A repeated dictionary key with a string value concatenates`(chunk: Int) throws {
    let values = try self.parse(
      #"{"a":"x","a":"y"}"#, as: StreamDictionary<String>.self, chunk: chunk
    )
    expectNoDifference(values["a"], "xy")
  }

  // MARK: - Object fields

  @Test(arguments: [Int.max, 7, 1])
  func `A repeated array field resumes the array it already has`(chunk: Int) throws {
    let model = try self.parse(
      #"{"values":[1,2],"values":[3]}"#, as: ReentryModel.Partial.self, chunk: chunk
    )
    expectNoDifference(model.values, [1, 2, 3], "the second array appends rather than replacing")
  }

  @Test(arguments: [Int.max, 7, 1])
  func `A repeated object field merges into the object it already has`(chunk: Int) throws {
    let model = try self.parse(
      #"{"nested":{"a":1},"nested":{"b":2}}"#, as: ReentryModel.Partial.self, chunk: chunk
    )
    expectNoDifference(model.nested, ReentryInner.Partial(a: 1, b: 2), "the second object merges")
  }

  @Test(arguments: [Int.max, 7, 1])
  func `A repeated dictionary field merges into the dictionary it already has`(
    chunk: Int
  ) throws {
    let model = try self.parse(
      #"{"counts":{"a":1},"counts":{"b":2}}"#, as: ReentryModel.Partial.self, chunk: chunk
    )
    expectNoDifference(model.counts, ["a": 1, "b": 2], "the second dictionary merges")
  }

  @Test
  func `A repeated dictionary field with a repeated inner key keeps the last inner value`() throws {
    let model = try self.parse(
      #"{"counts":{"a":1},"counts":{"a":2}}"#, as: ReentryModel.Partial.self
    )
    expectNoDifference(model.counts, ["a": 2])
  }

  // MARK: - Dictionary values

  @Test(arguments: [Int.max, 7, 1])
  func `A repeated dictionary key with an array value resumes that array`(chunk: Int) throws {
    let counts = try self.parse(
      #"{"a":[1],"b":[9],"a":[2]}"#, as: StreamDictionary<StreamArray<Int>>.self, chunk: chunk
    )
    expectNoDifference(counts.count, 2)
    expectNoDifference(counts.keys, ["a", "b"], "the repeated key stays in its original position")
    expectNoDifference(counts["a"], [1, 2])
    expectNoDifference(counts["b"], [9])
  }

  @Test(arguments: [Int.max, 7, 1])
  func `A repeated dictionary key with an object value merges that object`(chunk: Int) throws {
    let objects = try self.parse(
      #"{"x":{"a":1},"x":{"b":2}}"#, as: StreamDictionary<ReentryInner.Partial>.self, chunk: chunk
    )
    expectNoDifference(objects.count, 1)
    expectNoDifference(objects["x"], ReentryInner.Partial(a: 1, b: 2))
  }

  @Test(arguments: [Int.max, 7, 1])
  func `A repeated dictionary key with a dictionary value merges that dictionary`(
    chunk: Int
  ) throws {
    let nested = try self.parse(
      #"{"x":{"a":1},"x":{"b":2}}"#,
      as: StreamDictionary<StreamDictionary<Int>>.self,
      chunk: chunk
    )
    expectNoDifference(nested["x"], ["a": 1, "b": 2])
  }

  // Not specific to a repeat, since the first occurrence would fail the same way, but a repeated
  // key is what most easily produces it.
  @Test
  func `A repeated dictionary key that changes to a scalar is a type mismatch`() throws {
    let error = #expect(throws: JSONParsingError.self) {
      try self.parse(#"{"a":[1],"a":5}"#, as: StreamDictionary<StreamArray<Int>>.self)
    }
    guard case .sinkRejectedToken(let failure)? = error?.reason else {
      Issue.record("expected a sink rejection, got \(String(describing: error?.reason))")
      return
    }
    expectNoDifference(failure.reason, .typeMismatch)
  }

  // MARK: - A container arriving at a destination that cannot hold it

  // A matched scalar field has a nonnegative field identifier even though `enterField` cannot
  // return a frame for it, which distinguishes it from a key the schema never matched.

  @Test(arguments: [Int.max, 7, 1])
  func `A container at a scalar object field is rejected`(chunk: Int) {
    expectNoDifference(
      self.failure(#"{"a":1,"a":[2,3]}"#, as: ReentryInner.Partial.self, chunk: chunk),
      .typeMismatch
    )
  }

  @Test(arguments: [Int.max, 7, 1])
  func `A container at a scalar dictionary value is rejected`(chunk: Int) {
    expectNoDifference(
      self.failure(#"{"a":1,"a":[2,3]}"#, as: StreamDictionary<Int>.self, chunk: chunk),
      .typeMismatch
    )
  }

  @Test
  func `A container at a scalar dictionary value is rejected on first occurrence`() {
    expectNoDifference(
      self.failure(#"{"a":[2,3]}"#, as: StreamDictionary<Int>.self),
      .typeMismatch
    )
  }

  @Test(arguments: [Int.max, 7, 1])
  func `A container at a scalar array element is rejected`(chunk: Int) {
    expectNoDifference(
      self.failure("[[2,3]]", as: StreamArray<Int>.self, chunk: chunk),
      .typeMismatch
    )
    expectNoDifference(
      self.failure(#"[{"a":1}]"#, as: StreamArray<Int>.self, chunk: chunk),
      .typeMismatch
    )
  }

  @Test(arguments: [Int.max, 7, 1])
  func `An object at an array destination is rejected`(chunk: Int) {
    expectNoDifference(
      self.failure(#"[{"a":1}]"#, as: StreamArray<StreamArray<Int>>.self, chunk: chunk),
      .typeMismatch
    )
    expectNoDifference(
      self.failure(#"{"values":{"a":1}}"#, as: ReentryModel.Partial.self, chunk: chunk),
      .typeMismatch
    )
    expectNoDifference(
      self.failure(#"{"a":1}"#, as: StreamArray<Int>.self, chunk: chunk),
      .typeMismatch
    )
  }

  @Test(arguments: [Int.max, 7, 1])
  func `An array at an object or dictionary destination is rejected`(chunk: Int) {
    expectNoDifference(
      self.failure(
        #"{"nested":[1,2]}"#, as: ReentryModel.Partial.self, chunk: chunk
      ),
      .typeMismatch
    )
    expectNoDifference(
      self.failure("[1,2]", as: StreamDictionary<Int>.self, chunk: chunk),
      .typeMismatch
    )
    expectNoDifference(
      self.failure(
        #"{"x":[1,2]}"#, as: StreamDictionary<ReentryInner.Partial>.self, chunk: chunk
      ),
      .typeMismatch
    )
  }

  // MARK: - Array elements

  // Every element opens a fresh slot, which is what makes `_openElement` safe to hand out a pointer
  // to.
  @Test(arguments: [Int.max, 7, 1])
  func `Array elements are never re-entered`(chunk: Int) throws {
    let rows = try self.parse(
      "[[1],[2],[3]]", as: StreamArray<StreamArray<Int>>.self, chunk: chunk
    )
    expectNoDifference(rows, [[1], [2], [3]])
  }
}
