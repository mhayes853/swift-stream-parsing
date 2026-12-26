#if Foundation && canImport(Foundation)
  import CustomDump
  import Foundation
  import Testing

  import StreamParsing
  import StreamParsingCore

  @StreamParseable
  private struct FoundationEvent: Equatable {
    @StreamParseableMember(key: "created_at", completedConversion: ISO8601Date.self)
    var createdAt: Date = .distantPast

    @StreamParseableMember(completedConversion: UnixSecondsDate.self)
    var seen: Date? = nil

    @StreamParseableMember(completedConversion: UnixMillisecondsDate.Array.self)
    var starts: [Date] = []

    var link: URL
    var mirrors: [URL] = []
    var id: UUID
    var related: [UUID?] = []
  }

  @Suite
  struct `Foundation Date URL And UUID Tests` {
    private static let document = #"""
      {"created_at":"2013-01-10T07:58:30Z","seen":1357804710.5,"starts":[1372701600000,1],\#
      "link":"https://api.github.com/repos/a/b","mirrors":["https://x.test/1"],\#
      "id":"E621E1F8-C36C-495A-93FC-0C247A3E6E5F","related":[null,"e621e1f8-c36c-495a-93fc-0c247a3e6e5f"]}
      """#

    private static let uuid = UUID(uuidString: "E621E1F8-C36C-495A-93FC-0C247A3E6E5F")!

    private static let expected = FoundationEvent(
      createdAt: Date(timeIntervalSince1970: 1_357_804_710),
      seen: Date(timeIntervalSince1970: 1_357_804_710.5),
      starts: [Date(timeIntervalSince1970: 1_372_701_600), Date(timeIntervalSince1970: 0.001)],
      link: URL(string: "https://api.github.com/repos/a/b")!,
      mirrors: [URL(string: "https://x.test/1")!],
      id: uuid,
      related: [nil, uuid]
    )

    @Test
    func `Parses Every Member`() throws {
      let event = try Array(Self.document.utf8).parse(FoundationEvent.self, from: .json())
      expectNoDifference(event, Self.expected)
    }

    @Test
    func `Every Split Parses The Same`() throws {
      let bytes = Array(Self.document.utf8)
      for split in 0...bytes.count {
        let event = try [Array(bytes[..<split]), Array(bytes[split...])]
          .parse(FoundationEvent.self, from: .json())
        expectNoDifference(event, Self.expected)
      }
    }

    @Test
    func `A Model Round Trips Through Its Partial`() throws {
      expectNoDifference(FoundationEvent(streamPartial: Self.expected.streamPartialValue), Self.expected)
    }

    // MARK: - ISO 8601

    // Each against `ISO8601FormatStyle`, the reading a hand-written strategy would otherwise call.
    @Test(arguments: [
      "2013-01-10T07:58:30Z",
      "1970-01-01T00:00:00Z",
      "1969-12-31T23:59:59Z",
      "2000-02-29T12:00:00Z",
      "2024-12-31T23:59:59Z",
      "1582-10-15T00:00:00Z",
      "9999-12-31T23:59:59Z",
      "2013-01-10t07:58:30z",
      "2013-01-10T07:58:30+05:30",
      "2013-01-10T07:58:30-08:00",
    ])
    func `Whole Seconds Match Foundation`(text: String) throws {
      let date = try ISO8601Date.value(fromCompletedSource: StreamString(text))
      let foundation = try Date.ISO8601FormatStyle().parse(text.uppercased())
      expectNoDifference(date, foundation)
    }

    // RFC 3339 and ISO 8601 count in the proleptic Gregorian calendar. Foundation's calendar is
    // Julian before 1582-10-15 and reads this two days earlier, which is why the comparison above
    // starts at that day.
    @Test
    func `Dates Before 1582 Are Proleptic Gregorian`() throws {
      let date = try ISO8601Date.value(fromCompletedSource: StreamString("0001-01-01T00:00:00Z"))
      expectNoDifference(date.timeIntervalSince1970, -62_135_596_800)
    }

    @Test(arguments: [
      ("2013-01-10T07:58:30.5Z", 0.5),
      ("2013-01-10T07:58:30.123Z", 0.123),
      ("2013-01-10T07:58:30.000001Z", 0.000_001),
      ("2013-01-10T07:58:30.123456789Z", 0.123_456_789),
      // Digits past the ninth are read and dropped.
      ("2013-01-10T07:58:30.1234567891234Z", 0.123_456_789),
    ])
    func `Fractional Seconds Are Kept To The Nanosecond`(text: String, fraction: Double) throws {
      let date = try ISO8601Date.value(fromCompletedSource: StreamString(text))
      let whole = Date(timeIntervalSince1970: 1_357_804_710)
      #expect(abs(date.timeIntervalSince(whole) - fraction) < 1e-7)
    }

    @Test(arguments: [
      ("2013-01-10", 10),
      ("2013-01-10T07:58:30", 19),
      ("2013-01-10 07:58:30Z", 10),
      ("20130110T075830Z", 4),
      ("2013-13-10T07:58:30Z", 5),
      ("2013-02-29T07:58:30Z", 8),
      ("2013-01-10T24:00:00Z", 11),
      ("2013-01-10T07:60:30Z", 14),
      ("2013-01-10T07:58:60Z", 17),
      ("2013-01-10T07:58:30.Z", 20),
      ("2013-01-10T07:58:30+0530", 22),
      ("2013-01-10T07:58:30Zjunk", 20),
      ("", 0),
    ])
    func `Malformed Timestamps Name The Byte`(text: String, byteOffset: Int) throws {
      #expect(throws: ISO8601Date.ConversionError(byteOffset: byteOffset)) {
        _ = try ISO8601Date.value(fromCompletedSource: StreamString(text))
      }
    }

    @Test
    func `A Malformed Timestamp Fails The Parse`() throws {
      var stream = PartialsStream<FoundationEvent.Partial>(from: .json())
      do {
        try stream.next(#"{"created_at":"2013-01-10"}"#.utf8)
        Issue.record("a date without a time converted")
      } catch let error as JSONParsingError {
        expectNoDifference(error.reason, .sinkRejectedToken(.init(reason: .conversionFailed)))
        expectNoDifference(stream.current.createdAt?.conversionError, .init(byteOffset: 10))
      }
    }

    @Test(arguments: [
      0.0, 1_357_804_710, 1_357_804_710.5, 1_357_804_710.123_456, -1, -86_400.25, 253_402_300_799,
      -62_135_596_800,
    ])
    func `Formatting Round Trips`(seconds: Double) throws {
      let date = Date(timeIntervalSince1970: seconds)
      let source = ISO8601Date.convertFromValue(date)
      let back = try ISO8601Date.value(fromCompletedSource: source)
      #expect(abs(back.timeIntervalSince(date)) < 1e-6)
    }

    @Test
    func `Formatting Writes UTC And Trims The Fraction`() {
      expectNoDifference(
        String(ISO8601Date.convertFromValue(Date(timeIntervalSince1970: 1_357_804_710))),
        "2013-01-10T07:58:30Z"
      )
      expectNoDifference(
        String(ISO8601Date.convertFromValue(Date(timeIntervalSince1970: 1_357_804_710.5))),
        "2013-01-10T07:58:30.5Z"
      )
      expectNoDifference(
        String(ISO8601Date.convertFromValue(Date(timeIntervalSince1970: -0.25))),
        "1969-12-31T23:59:59.75Z"
      )
    }

    // MARK: - Unix

    @Test
    func `Unix Strategies Read As JSONDecoder Does`() throws {
      struct Probe: Decodable { var at: Date }
      for (json, strategy, value) in [
        ("1357804710.5", JSONDecoder.DateDecodingStrategy.secondsSince1970, 0),
        ("1372701600123", .millisecondsSince1970, 1),
      ] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = strategy
        let expected = try decoder.decode(Probe.self, from: Data(#"{"at":\#(json)}"#.utf8)).at
        let date =
          value == 0
          ? try Array(json.utf8).parse(ConvertedPartial<UnixSecondsDate>.self, from: .json()).value
          : try Array(json.utf8).parse(ConvertedPartial<UnixMillisecondsDate>.self, from: .json())
            .value
        expectNoDifference(date, expected)
      }
    }

    // MARK: - URL

    @Test
    func `A URL Streams Its Text Then Converts At The Closing Quote`() throws {
      var stream = PartialsStream<FoundationEvent.Partial>(from: .json())
      try stream.next(#"{"link":"https://api.git"#.utf8)
      expectNoDifference(stream.current.link?.source, "https://api.git")
      expectNoDifference(stream.current.link?.value, nil)
      try stream.next(#"hub.com/x"}"#.utf8)
      expectNoDifference(stream.current.link?.value, URL(string: "https://api.github.com/x"))
    }

    @Test
    func `A String URL Rejects Fails The Parse`() throws {
      // `URL(string:)` takes almost anything; an empty string is what it refuses everywhere.
      #expect(throws: JSONParsingError.self) {
        _ = try Array(#""""#.utf8).parse(URL.self, from: .json())
      }
    }

    @Test
    func `A Missing URL Falls Back To About Blank`() throws {
      let partial = try Array(#"{"id":"E621E1F8-C36C-495A-93FC-0C247A3E6E5F"}"#.utf8)
        .parse(FoundationEvent.Partial.self, from: .json())
      expectNoDifference(FoundationEvent(orInitial: partial).link, URL(string: "about:blank"))
    }

    // MARK: - UUID

    @Test
    func `A UUID Decodes As It Streams`() throws {
      let text = #""E621E1F8-C36C-495A-93FC-0C247A3E6E5F""#
      let bytes = Array(text.utf8)
      for split in 0...bytes.count {
        var stream = PartialsStream<UUID>(from: .json())
        try stream.next(bytes[..<split])
        let current = stream.current.uuid
        if split < bytes.count - 1 { expectNoDifference(current, nil) }
        try stream.next(bytes[split...])
        let uuid = try stream.finish()
        expectNoDifference(uuid, Self.uuid)
      }
    }

    @Test(arguments: [
      #""E621E1F8C36C495A93FC0C247A3E6E5F""#,
      #""E621E1F8-C36C-495A-93FC-0C247A3E6E5""#,
      #""E621E1F8-C36C-495A-93FC-0C247A3E6E5F0""#,
      #""G621E1F8-C36C-495A-93FC-0C247A3E6E5F""#,
      #""{E621E1F8-C36C-495A-93FC-0C247A3E6E5F}""#,
      #""""#,
    ])
    func `Malformed UUIDs Fail The Parse`(text: String) throws {
      #expect(UUID(uuidString: String(text.dropFirst().dropLast())) == nil)
      var stream = PartialsStream<UUID>(from: .json())
      do {
        try stream.next(text.utf8)
        Issue.record("\(text) converted")
      } catch let error as JSONParsingError {
        expectNoDifference(error.reason, .sinkRejectedToken(.init(reason: .conversionFailed)))
      }
    }

    // Every position wrong in turn: a digit where a hyphen belongs, a hyphen or a non-hex letter
    // where a digit does. Whole, the string takes the one-span decode; split in two, the per-character
    // path. Both reject it, and both accept the untouched string in either case.
    @Test
    func `Each Misplaced Character Fails On Both Paths`() throws {
      let valid = Array("e621E1F8-c36c-495A-93fc-0C247a3E6E5f".utf8)
      for position in 0..<valid.count {
        var bytes = valid
        let isHyphen = [8, 13, 18, 23].contains(position)
        for replacement in isHyphen ? ["0", "f"] : ["-", "g", "G", " "] {
          bytes[position] = UInt8(ascii: Unicode.Scalar(replacement)!)
          let document = [UInt8(ascii: "\"")] + bytes + [UInt8(ascii: "\"")]
          #expect(throws: JSONParsingError.self) { _ = try document.parse(UUID.self, from: .json()) }
          #expect(throws: JSONParsingError.self) {
            _ = try [Array(document[..<10]), Array(document[10...])].parse(UUID.self, from: .json())
          }
        }
      }
      let document = [UInt8(ascii: "\"")] + valid + [UInt8(ascii: "\"")]
      let whole = try document.parse(UUID.self, from: .json())
      let split = try [Array(document[..<10]), Array(document[10...])].parse(UUID.self, from: .json())
      expectNoDifference(whole, Self.uuid)
      expectNoDifference(split, Self.uuid)
    }

    @Test
    func `A Missing UUID Falls Back To The Nil UUID`() throws {
      let partial = try Array(#"{"link":"https://x.test"}"#.utf8)
        .parse(FoundationEvent.Partial.self, from: .json())
      expectNoDifference(FoundationEvent(orInitial: partial).id.uuidString, "00000000-0000-0000-0000-000000000000")
    }

    @Test
    func `A UUID Partial Round Trips`() {
      expectNoDifference(StreamUUIDPartial(Self.uuid).uuid, Self.uuid)
      expectNoDifference(UUID(streamPartial: Self.uuid.streamPartialValue), Self.uuid)
      expectNoDifference(StreamUUIDPartial().uuid, nil)
    }
  }
#endif
