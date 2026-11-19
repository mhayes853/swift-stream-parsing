#if Foundation && canImport(Foundation)
  import Foundation

  // MARK: - Dates
  //
  // `Date` has no conformance of its own: how a document writes a date is a property of the
  // document, not of `Date`. The benchmark corpus alone has three spellings -- ISO 8601 in
  // github_events, Unix milliseconds in citm_catalog, `Sun Aug 31 00:29:15 +0000 2014` in twitter
  // -- and `JSONDecoder`'s default, seconds since 2001, is none of them. So a member names its
  // spelling with a strategy, as a base64 member names `StreamBase64Data`.

  /// Reads a date written as an RFC 3339 timestamp, the profile of ISO 8601 that JSON APIs use.
  ///
  /// ```swift
  /// @StreamParseable
  /// struct Event {
  ///   // "2013-01-10T07:58:30Z"
  ///   @StreamParseableMember(key: "created_at", completedConversion: ISO8601Date.self)
  ///   var createdAt: Date = .distantPast
  /// }
  /// ```
  ///
  /// Accepts `YYYY-MM-DDTHH:MM:SS`, then optional fractional seconds of any length, then `Z` or a
  /// `±HH:MM` offset. `T` and `Z` may be lowercase, as RFC 3339 allows. Fractional seconds are kept
  /// to the nanosecond, then rounded to what `Date` holds. Anything else -- a date without a time,
  /// a missing offset, ISO 8601's basic, week or ordinal forms, a leap second -- fails the parse
  /// with ``StreamSinkFailure/Reason/conversionFailed`` and leaves the reason in the partial's
  /// `conversionError`.
  ///
  /// Dates count in the proleptic Gregorian calendar, as RFC 3339 specifies. Foundation's
  /// `ISO8601FormatStyle` uses the Julian calendar before 1582-10-15, so the two read earlier
  /// dates days apart.
  ///
  /// `convertFromValue(_:)` writes UTC with `Z`, with as many fractional digits as the value needs.
  /// It covers the years 0000 through 9999, which is what four digits can spell.
  public enum ISO8601Date: StreamCompletedValueConversion {
    public typealias Source = StreamString
    public typealias Value = Date

    /// Why a timestamp was rejected: the offset of the first byte that does not fit the format,
    /// or of the field whose value is out of range.
    public struct ConversionError: Error, Hashable, Sendable {
      /// The byte offset into the timestamp.
      public var byteOffset: Int

      public init(byteOffset: Int) {
        self.byteOffset = byteOffset
      }
    }

    public static func convertToValue(_ source: borrowing Source.View) throws(ConversionError)
      -> Date
    {
      let text = source.value
      // A timestamp is at most a few dozen bytes, so it is always in the inline buffer; a string
      // long enough to have left it is read through a copy, and rejected by the walk all the same.
      let parsed: StreamTimestamp?
      let failure: Int
      if text.usesInlineStorage {
        (parsed, failure) = text.withInlineBuffer { streamParseRFC3339($0) }
      } else {
        var copy = String(text)
        (parsed, failure) = copy.withUTF8 { streamParseRFC3339($0) }
      }
      guard let parsed else { throw ConversionError(byteOffset: failure) }
      return parsed.date
    }

    public static func convertFromValue(_ value: Date) -> StreamString {
      var bytes = [UInt8]()
      streamFormatRFC3339(StreamTimestamp(value), into: &bytes)
      var text = StreamString()
      bytes.withUnsafeBufferPointer { text.append(utf8: $0) }
      return text
    }
  }

  /// Reads a date written as seconds since 1970, fractional or not: `1357804710`, `1357804710.5`.
  ///
  /// The same reading as `JSONDecoder.DateDecodingStrategy.secondsSince1970`.
  public enum UnixSecondsDate: StreamCompletedValueConversion {
    public typealias Source = Double
    public typealias Value = Date

    public static func convertToValue(_ source: borrowing Source.View) -> Date {
      Date(timeIntervalSince1970: source.value)
    }

    public static func convertFromValue(_ value: Date) -> Double {
      value.timeIntervalSince1970
    }
  }

  /// Reads a date written as milliseconds since 1970: `1372701600000`.
  ///
  /// The same reading as `JSONDecoder.DateDecodingStrategy.millisecondsSince1970`, including a
  /// fractional part.
  public enum UnixMillisecondsDate: StreamCompletedValueConversion {
    public typealias Source = Double
    public typealias Value = Date

    public static func convertToValue(_ source: borrowing Source.View) -> Date {
      Date(timeIntervalSince1970: source.value / 1000)
    }

    public static func convertFromValue(_ value: Date) -> Double {
      value.timeIntervalSince1970 * 1000
    }
  }

  // MARK: - RFC 3339

  // A point in time as whole seconds since 1970 and a nanosecond remainder (0 ..< 1e9), so neither
  // the parse nor the format goes through `Double` until the `Date` is built.
  struct StreamTimestamp: Equatable {
    var seconds: Int64
    var nanoseconds: Int32

    // The reference date is 2001-01-01, 978307200 seconds after 1970: subtracting in integers
    // first keeps the fraction's digits that a `timeIntervalSince1970` sum would round away.
    var date: Date {
      Date(
        timeIntervalSinceReferenceDate: Double(self.seconds &- 978_307_200)
          + Double(self.nanoseconds) / 1_000_000_000
      )
    }

    init(seconds: Int64, nanoseconds: Int32) {
      self.seconds = seconds
      self.nanoseconds = nanoseconds
    }

    init(_ date: Date) {
      let interval = date.timeIntervalSinceReferenceDate
      let whole = interval.rounded(.down)
      var nanoseconds = ((interval - whole) * 1_000_000_000).rounded()
      var seconds = Int64(whole) &+ 978_307_200
      if nanoseconds >= 1_000_000_000 {
        nanoseconds -= 1_000_000_000
        seconds &+= 1
      }
      self.init(seconds: seconds, nanoseconds: Int32(nanoseconds))
    }
  }

  // Days from 1970-01-01 to a proleptic Gregorian date, and back: Howard Hinnant's
  // `days_from_civil` / `civil_from_days`, which count in 400-year eras so every division is of a
  // non-negative number.
  func streamDaysFromCivil(year: Int, month: Int, day: Int) -> Int {
    let y = month <= 2 ? year &- 1 : year
    let era = (y >= 0 ? y : y &- 399) / 400
    let yearOfEra = y &- era &* 400
    let dayOfYear = (153 &* (month > 2 ? month &- 3 : month &+ 9) &+ 2) / 5 &+ day &- 1
    let dayOfEra = yearOfEra &* 365 &+ yearOfEra / 4 &- yearOfEra / 100 &+ dayOfYear
    return era &* 146_097 &+ dayOfEra &- 719_468
  }

  func streamCivilFromDays(_ days: Int) -> (year: Int, month: Int, day: Int) {
    let z = days &+ 719_468
    let era = (z >= 0 ? z : z &- 146_096) / 146_097
    let dayOfEra = z &- era &* 146_097
    let yearOfEra =
      (dayOfEra &- dayOfEra / 1460 &+ dayOfEra / 36524 &- dayOfEra / 146_096) / 365
    let dayOfYear = dayOfEra &- (365 &* yearOfEra &+ yearOfEra / 4 &- yearOfEra / 100)
    let shiftedMonth = (5 &* dayOfYear &+ 2) / 153
    let day = dayOfYear &- (153 &* shiftedMonth &+ 2) / 5 &+ 1
    let month = shiftedMonth < 10 ? shiftedMonth &+ 3 : shiftedMonth &- 9
    let year = yearOfEra &+ era &* 400 &+ (month <= 2 ? 1 : 0)
    return (year, month, day)
  }

  // Parses one whole timestamp. Returns the timestamp, or `nil` and the offset of the first byte
  // that does not fit (or of the field out of range). Fixed positions up to the seconds, so the
  // first nineteen bytes are read without a cursor.
  func streamParseRFC3339(_ bytes: UnsafeBufferPointer<UInt8>) -> (StreamTimestamp?, Int) {
    let count = bytes.count

    // The value of the ASCII digit at `offset`, or nil past the end or for any other byte.
    @inline(__always) func digit(_ offset: Int) -> Int? {
      guard offset < count else { return nil }
      let value = bytes[offset] &- UInt8(ascii: "0")
      return value < 10 ? Int(value) : nil
    }
    @inline(__always) func byte(_ offset: Int) -> UInt8 {
      offset < count ? bytes[offset] : 0
    }
    // Reads `width` digits at `offset`, or names the first offset that is not one.
    @inline(__always) func number(_ offset: Int, _ width: Int) -> (Int?, Int) {
      var value = 0
      for index in offset..<(offset &+ width) {
        guard let next = digit(index) else { return (nil, index) }
        value = value &* 10 &+ next
      }
      return (value, offset)
    }

    // YYYY-MM-DDTHH:MM:SS
    let (yearValue, yearFailure) = number(0, 4)
    guard let year = yearValue else { return (nil, yearFailure) }
    guard byte(4) == UInt8(ascii: "-") else { return (nil, 4) }
    let (monthValue, monthFailure) = number(5, 2)
    guard let month = monthValue else { return (nil, monthFailure) }
    guard byte(7) == UInt8(ascii: "-") else { return (nil, 7) }
    let (dayValue, dayFailure) = number(8, 2)
    guard let day = dayValue else { return (nil, dayFailure) }
    guard byte(10) | 0x20 == UInt8(ascii: "t") else { return (nil, 10) }
    let (hourValue, hourFailure) = number(11, 2)
    guard let hour = hourValue else { return (nil, hourFailure) }
    guard byte(13) == UInt8(ascii: ":") else { return (nil, 13) }
    let (minuteValue, minuteFailure) = number(14, 2)
    guard let minute = minuteValue else { return (nil, minuteFailure) }
    guard byte(16) == UInt8(ascii: ":") else { return (nil, 16) }
    let (secondValue, secondFailure) = number(17, 2)
    guard let second = secondValue else { return (nil, secondFailure) }

    guard (1...12).contains(month) else { return (nil, 5) }
    let isLeap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
    let monthDays: Int
    switch month {
    case 2: monthDays = isLeap ? 29 : 28
    case 4, 6, 9, 11: monthDays = 30
    default: monthDays = 31
    }
    guard (1...monthDays).contains(day) else { return (nil, 8) }
    guard hour < 24 else { return (nil, 11) }
    guard minute < 60 else { return (nil, 14) }
    // 60 is a leap second, which `Date` cannot hold, so it is rejected rather than rolled over.
    guard second < 60 else { return (nil, 17) }

    // Fraction: one digit or more, the first nine kept.
    var cursor = 19
    var nanoseconds = 0
    if byte(cursor) == UInt8(ascii: ".") {
      cursor &+= 1
      let start = cursor
      var scale = 100_000_000
      while let next = digit(cursor) {
        nanoseconds &+= next &* scale
        scale /= 10
        cursor &+= 1
      }
      guard cursor > start else { return (nil, cursor) }
    }

    // Offset: `Z`, or a sign and HH:MM, and then the end.
    var offsetSeconds = 0
    let designator = byte(cursor)
    if designator | 0x20 == UInt8(ascii: "z") {
      cursor &+= 1
    } else if designator == UInt8(ascii: "+") || designator == UInt8(ascii: "-") {
      let (offsetHourValue, offsetHourFailure) = number(cursor &+ 1, 2)
      guard let offsetHour = offsetHourValue else { return (nil, offsetHourFailure) }
      guard byte(cursor &+ 3) == UInt8(ascii: ":") else { return (nil, cursor &+ 3) }
      let (offsetMinuteValue, offsetMinuteFailure) = number(cursor &+ 4, 2)
      guard let offsetMinute = offsetMinuteValue else { return (nil, offsetMinuteFailure) }
      guard offsetHour < 24 else { return (nil, cursor &+ 1) }
      guard offsetMinute < 60 else { return (nil, cursor &+ 4) }
      offsetSeconds = offsetHour &* 3600 &+ offsetMinute &* 60
      if designator == UInt8(ascii: "-") { offsetSeconds = -offsetSeconds }
      cursor &+= 6
    } else {
      return (nil, cursor)
    }
    guard cursor == count else { return (nil, cursor) }

    let days = streamDaysFromCivil(year: year, month: month, day: day)
    let seconds = days &* 86_400 &+ hour &* 3600 &+ minute &* 60 &+ second &- offsetSeconds
    return (StreamTimestamp(seconds: Int64(seconds), nanoseconds: Int32(nanoseconds)), count)
  }

  // Writes `YYYY-MM-DDTHH:MM:SS[.fraction]Z` in UTC, the fraction trimmed of trailing zeros.
  func streamFormatRFC3339(_ timestamp: StreamTimestamp, into bytes: inout [UInt8]) {
    let seconds = Int(timestamp.seconds)
    // Floor division, so a moment before 1970 lands on the day it falls in.
    let days = seconds >= 0 ? seconds / 86_400 : (seconds &- 86_399) / 86_400
    let secondOfDay = seconds &- days &* 86_400
    let (year, month, day) = streamCivilFromDays(days)

    // Zero-padded to `width`, or wider for a value that needs it (a year past 9999, which the
    // parse then rejects: four digits is the format).
    func write(_ value: Int, width: Int) {
      var divisor = 1
      for _ in 1..<width { divisor &*= 10 }
      while value / divisor >= 10 { divisor &*= 10 }
      var remaining = value
      while divisor > 0 {
        bytes.append(UInt8(ascii: "0") &+ UInt8(truncatingIfNeeded: remaining / divisor))
        remaining %= divisor
        divisor /= 10
      }
    }

    bytes.reserveCapacity(30)
    write(year, width: 4)
    bytes.append(UInt8(ascii: "-"))
    write(month, width: 2)
    bytes.append(UInt8(ascii: "-"))
    write(day, width: 2)
    bytes.append(UInt8(ascii: "T"))
    write(secondOfDay / 3600, width: 2)
    bytes.append(UInt8(ascii: ":"))
    write(secondOfDay / 60 % 60, width: 2)
    bytes.append(UInt8(ascii: ":"))
    write(secondOfDay % 60, width: 2)
    if timestamp.nanoseconds != 0 {
      var fraction = Int(timestamp.nanoseconds)
      var width = 9
      while fraction % 10 == 0 {
        fraction /= 10
        width &-= 1
      }
      bytes.append(UInt8(ascii: "."))
      write(fraction, width: width)
    }
    bytes.append(UInt8(ascii: "Z"))
  }
#endif
