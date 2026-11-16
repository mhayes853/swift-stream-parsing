import CustomDump
import StreamParsing
import Testing

private enum CollectionConversionError: Error, Equatable { case negative }

// Doubles a non-negative integer, so a converted element is told apart from its source.
private enum Doubled: StreamCompletedValueConversion {
  typealias Source = Int
  static func convertToValue(_ source: borrowing Source.View) throws(CollectionConversionError)
    -> Int
  {
    guard source.value >= 0 else { throw .negative }
    return source.value * 2
  }
  static func convertFromValue(_ value: Int) -> Int { value / 2 }
}

// A string source, so a split inside an element's token is exercised.
private enum Shouted: StreamCompletedValueConversion {
  typealias Source = String
  static func convertToValue(_ source: borrowing Source.View) -> String {
    source.value.uppercased()
  }
  static func convertFromValue(_ value: String) -> String { value.lowercased() }
}

@StreamParseable
private struct Timeline: Equatable {
  @StreamParseableMember(completedConversion: Doubled.Array.self)
  var values: [Int] = []

  @StreamParseableMember(completedConversion: Doubled.Optional.Array.self)
  var gaps: [Int?] = []

  @StreamParseableMember(completedConversion: Doubled.Dictionary.self)
  var named: [String: Int] = [:]

  @StreamParseableMember(completedConversion: Shouted.Array.Dictionary.self)
  var groups: [String: [String]] = [:]

  @StreamParseableMember(completedConversion: Doubled.Array.self)
  var optional: [Int]? = nil
}

@Suite
struct `Collection Conversion Tests` {
  private static let document = #"""
    {"values":[1,2,3],"gaps":[1,null,3],"named":{"a":1,"b":2},\#
    "groups":{"x":["a","bc"],"y":[]},"optional":[5]}
    """#

  private static let expected = Timeline(
    values: [2, 4, 6],
    gaps: [2, nil, 6],
    named: ["a": 2, "b": 4],
    groups: ["x": ["A", "BC"], "y": []],
    optional: [10]
  )

  @Test
  func `Every Collection Shape Converts Its Elements`() throws {
    let timeline = try Array(Self.document.utf8).parse(Timeline.self, from: .json())
    expectNoDifference(timeline, Self.expected)
  }

  @Test
  func `Every Split Converts The Same`() throws {
    let bytes = Array(Self.document.utf8)
    for split in 0...bytes.count {
      let timeline = try [Array(bytes[..<split]), Array(bytes[split...])]
        .parse(Timeline.self, from: .json())
      expectNoDifference(timeline, Self.expected)
    }
  }

  // The array's own value waits for `]`; each element's is cached at its own closing token. A
  // number is not delivered until a byte ends it, so `3` is not yet an element; an open string is
  // one, with its source so far and no value.
  @Test
  func `Elements Convert As They Complete`() throws {
    var stream = PartialsStream<Timeline.Partial>(from: .json())
    try stream.next(#"{"values":[1,2,3"#.utf8)
    let values = try #require(stream.current.values)
    expectNoDifference(values.value, nil)
    expectNoDifference(values.source.map(\.value), [2, 4])
    try stream.next(#"],"groups":{"x":["ab","c"#.utf8)
    expectNoDifference(stream.current.values?.value, [2, 4, 6])
    let group = try #require(stream.current.groups?.source["x"])
    expectNoDifference(group.value, nil)
    expectNoDifference(group.source.map(\.value), ["AB", nil])
    expectNoDifference(group.source.last?.source, "c")
  }

  @Test
  func `An Element Failure Fails The Parse At The Element`() throws {
    let json = #"{"values":[1,-2,3]}"#
    var stream = PartialsStream<Timeline.Partial>(from: .json())
    do {
      try stream.next(json.utf8)
      Issue.record("a negative element converted")
    } catch let error as JSONParsingError {
      expectNoDifference(error.reason, .sinkRejectedToken(.init(reason: .conversionFailed)))
      // Reported on the element's token, not at the array's `]`.
      #expect(error.byteOffset < Array(json.utf8).firstIndex(of: UInt8(ascii: "]"))!)
      let element = try #require(stream.current.values?.source.last)
      expectNoDifference(element.conversionError, .negative)
    }
  }

  @Test
  func `A Dictionary Value Failure Fails The Parse`() throws {
    #expect(throws: JSONParsingError.self) {
      _ = try Array(#"{"named":{"a":1,"b":-1}}"#.utf8).parse(Timeline.self, from: .json())
    }
  }

  // Passing null through `ConvertedPartial` leaves a source with no null of its own rejecting it.
  @Test
  func `A Null Element Without Optional Is A Type Mismatch`() throws {
    var stream = PartialsStream<Timeline.Partial>(from: .json())
    do {
      try stream.next(#"{"values":[1,null]}"#.utf8)
      Issue.record("a null element converted without `.Optional`")
    } catch let error as JSONParsingError {
      expectNoDifference(error.reason, .sinkRejectedToken(.init(reason: .typeMismatch)))
    }
  }

  @Test
  func `A Null Optional Member Is Nil`() throws {
    let timeline = try Array(#"{"optional":null}"#.utf8).parse(
      Timeline.Partial.self,
      from: .json()
    )
    #expect(timeline.optional == nil)
    expectNoDifference(Timeline(orInitial: timeline).optional, nil)
  }

  @Test
  func `Strict Conversion Waits For The Collection To Close`() throws {
    var stream = PartialsStream<Timeline.Partial>(from: .json())
    try stream.next(#"{"values":[1,2"#.utf8)
    #expect(Timeline(streamPartial: stream.current) == nil)
    // The total conversion keeps the member's default until the array closes.
    expectNoDifference(Timeline(orInitial: stream.current).values, [])
  }

  @Test
  func `A Model Round Trips Through Its Partial`() throws {
    let partial = Self.expected.streamPartialValue
    expectNoDifference(partial.values?.source.map(\.value), [2, 4, 6])
    expectNoDifference(partial.gaps?.source.map { $0.value }, [.some(2), .some(nil), .some(6)])
    expectNoDifference(Timeline(streamPartial: partial), Self.expected)
  }

  // A source assembled by hand has elements nothing converted: collecting converts them.
  @Test
  func `A Hand Built Source Converts Its Elements`() throws {
    let source = StreamArray([ConvertedPartial<Doubled>(completedSource: 4), .init()])
    let values = try StreamArrayConversion<Doubled>.value(fromCompletedSource: source)
    expectNoDifference(values, [8, 0])
    let failed = StreamArray([ConvertedPartial<Doubled>(completedSource: -1)])
    #expect(throws: CollectionConversionError.negative) {
      _ = try Doubled.Array.value(fromCompletedSource: failed)
    }
  }

  @Test
  func `A Top Level Collection Parses Into Its Converted Partial`() throws {
    let dates = try Array("[1,null,3]".utf8).parse(
      ConvertedPartial<Doubled.Optional.Array>.self,
      from: .json()
    )
    expectNoDifference(dates.value, [2, nil, 6])
  }
}
