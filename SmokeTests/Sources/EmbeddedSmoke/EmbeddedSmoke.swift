import StreamParsingCore

// Links under Embedded Swift to catch existentials, metatypes, key paths, and untyped throws
// that compile on Darwin but fail lowering or linking here.

// MARK: - Sinks

// Allocation-free sink so the token path lowers without String or Array.
struct SmokeSink: StreamParseSink {
  var streamFailure: StreamSinkFailure?

  var objects = 0
  var arrays = 0
  var keys = 0
  var strings = 0
  var numbers = 0
  var booleans = 0
  var nulls = 0

  var keyWordChecksum: UInt64 = 0
  var stringByteChecksum: UInt64 = 0
  var magnitudeSum: UInt64 = 0

  // Both opens answer `.stream` so that the whole token path is lowered.
  mutating func beginObject() -> StreamContainerDisposition {
    self.objects &+= 1
    return .stream
  }
  mutating func endObject() {}
  mutating func beginArray() -> StreamContainerDisposition {
    self.arrays &+= 1
    return .stream
  }
  mutating func endArray() {}

  mutating func key(_ bytes: Span<UInt8>) {
    self.keys &+= 1
    self.keyWordChecksum = self.keyWordChecksum &+ bytes._streamPaddedLeadingWord()
  }

  mutating func string(_ bytes: Span<UInt8>) {
    self.strings &+= 1
    self.stringChunk(bytes)
  }

  mutating func stringBegin() { self.strings &+= 1 }

  mutating func stringChunk(_ bytes: Span<UInt8>) {
    var index = 0
    while index < bytes.count {
      self.stringByteChecksum = self.stringByteChecksum &* 31 &+ UInt64(bytes[index])
      index &+= 1
    }
  }

  mutating func stringEnd() {}

  mutating func number(_ bytes: Span<UInt8>, info: NumberInfo) {
    self.numbers &+= 1
    self.magnitudeSum = self.magnitudeSum &+ info.magnitude
    if let value = Int(streamParsing: bytes, info: info) {
      self.magnitudeSum = self.magnitudeSum &+ UInt64(value.magnitude)
    }
  }

  mutating func boolean(_ value: Bool) { self.booleans &+= 1 }
  mutating func null() { self.nulls &+= 1 }
}

// MARK: - Driving the parser

func parse(
  _ payload: StaticString,
  chunk: Int,
  buffer: UnsafeMutableBufferPointer<UInt8>
) -> SmokeSink {
  var parser = JSONParser(buffer: buffer)
  var sink = SmokeSink()
  payload.withUTF8Buffer { input in
    var offset = 0
    while offset < input.count {
      let count = min(chunk, input.count - offset)
      let slice = UnsafeBufferPointer(start: input.baseAddress! + offset, count: count)
      try! parser.parse(slice, into: &sink)
      offset += count
    }
    try! parser.finish(into: &sink)
  }
  return sink
}

// MARK: - Partial to whole

// Closure rather than KeyPath: key paths compile on Darwin but fail to lower in Embedded Swift.

struct Reading {
  var meters: Int
}

extension Reading: StreamParseable {
  typealias Partial = Int?

  var streamPartialValue: Partial { self.meters }

  init?(streamPartial partial: Partial) {
    guard let meters = Self._streamValue({ $0.meters }, partial) else { return nil }
    self.meters = meters
  }

  init(orInitial partial: Partial) {
    self.meters = Self._streamValueOrInitial({ $0.meters }, partial)
  }
}

struct Nested {
  var inner: Reading?
}

extension Nested: StreamParseable {
  typealias Partial = Reading.Partial?

  var streamPartialValue: Partial { self.inner.streamPartialValue }

  init?(streamPartial partial: Partial) {
    guard let inner = Self._streamValue({ $0.inner }, partial) else { return nil }
    self.inner = inner
  }

  init(orInitial partial: Partial) {
    self.inner = Self._streamValueOrInitial({ $0.inner }, partial)
  }
}

// MARK: - Completed conversions

enum NonnegativeConversion: StreamCompletedValueConversion {
  typealias Source = Int
  enum Invalid: Error { case negative }

  static func convertToValue(_ source: borrowing Source.View) throws(Invalid) -> Int {
    guard source.value >= 0 else { throw .negative }
    return source.value * 2
  }

  static func convertFromValue(_ value: Int) -> Int { value / 2 }
}

enum BooleanConversion: StreamCompletedValueConversion {
  typealias Source = Bool

  static func convertToValue(_ source: borrowing Source.View) -> Int {
    source.value ? 1 : 0
  }

  static func convertFromValue(_ value: Int) -> Bool { value != 0 }
}

// Forward scalar tokens to the conversion schema without pulling in PartialSink's unrelated
// floating-point routes: the installed wasm SDK lacks their strtod/strtof runtime symbols.
struct ConversionSmokeSink: StreamParseSink {
  var streamFailure: StreamSinkFailure?
  let root: UnsafeMutableRawPointer
  let schema: StreamSchema

  mutating func number(_ bytes: Span<UInt8>, info: NumberInfo) {
    record(schema.applyNumber(root, StreamSchema.wholeValueField, bytes, info))
  }

  mutating func boolean(_ value: Bool) {
    record(schema.applyBoolean(root, StreamSchema.wholeValueField, value))
  }

  mutating func beginObject() -> StreamContainerDisposition { preconditionFailure() }
  mutating func endObject() { preconditionFailure() }
  mutating func beginArray() -> StreamContainerDisposition { preconditionFailure() }
  mutating func endArray() { preconditionFailure() }
  mutating func key(_ bytes: Span<UInt8>) { preconditionFailure() }
  mutating func stringBegin() {
    record(schema.applyString(root, StreamSchema.wholeValueField, Span(), StringInfo(flags: .begin)))
  }

  mutating func stringChunk(_ bytes: Span<UInt8>) {
    record(schema.applyString(root, StreamSchema.wholeValueField, bytes, StringInfo()))
  }

  mutating func stringEnd() {
    record(schema.applyString(root, StreamSchema.wholeValueField, Span(), StringInfo(flags: .end)))
  }

  mutating func null() { preconditionFailure() }

  mutating func record(_ result: StreamApplyResult) {
    if result != .applied {
      precondition(result == .conversionFailed)
      streamFailure = StreamSinkFailure(reason: .conversionFailed)
    }
  }
}

func parseConverted<C: StreamCompletedValueConversion>(
  _ payload: StaticString,
  into value: inout ConvertedPartial<C>
) -> JSONParsingError? {
  withUnsafeMutablePointer(to: &value) { storage in
    var sink = ConversionSmokeSink(
      root: UnsafeMutableRawPointer(storage),
      schema: ConvertedPartial<C>.streamSchema
    )
    var parser = JSONParser()
    return payload.withUTF8Buffer { input -> JSONParsingError? in
      do throws(JSONParsingError) {
        for byte in input { try parser.parse(byte: byte, into: &sink) }
        try parser.finish(into: &sink)
        return nil
      } catch {
        return error
      }
    }
  }
}

func checkCompletedConversions() {
  var number = ConvertedPartial<NonnegativeConversion>()
  precondition(parseConverted("12 ", into: &number) == nil)
  precondition(number.value == 24)
  precondition(number.conversionError == nil)
  let rebuilt = ConvertedPartial<NonnegativeConversion>(value: 24)
  precondition(rebuilt.source == 12)
  precondition(rebuilt.value == 24)

  var invalid = ConvertedPartial<NonnegativeConversion>()
  let failure = parseConverted("-1 ", into: &invalid)
  precondition(failure?.reason == .sinkRejectedToken(.init(reason: .conversionFailed)))
  precondition(invalid.conversionError == .negative)
  precondition(invalid.value == nil)

  var boolean = ConvertedPartial<BooleanConversion>()
  precondition(parseConverted("true", into: &boolean) == nil)
  precondition(boolean.value == 1)
}

// MARK: - Delegated routes

// Must classify without runtime metatypes to lower in Embedded Swift.
func checkDelegatedRoutes() {
  var count: Int? = nil
  precondition(_streamDelegatedFieldRoute(&count).kind == .int)

  var converted: ConvertedPartial<NonnegativeConversion>? = nil
  let route = _streamDelegatedFieldRoute(&converted)
  precondition(route.kind == .delegated)
  withUnsafeMutablePointer(to: &converted) { storage in
    var sink = ConversionSmokeSink(root: UnsafeMutableRawPointer(storage), schema: route.schema!)
    var parser = JSONParser()
    let payload: StaticString = "21 "
    payload.withUTF8Buffer { input in
      for byte in input { try! parser.parse(byte: byte, into: &sink) }
      try! parser.finish(into: &sink)
    }
    precondition(sink.streamFailure == nil)
  }
  precondition(converted?.value == 42)

  var nullable: Int?? = .some(5)
  precondition(_streamDelegatedApplyNull(&nullable) == .applied)
  precondition(nullable == .some(nil))
  var plain: Int? = 5
  precondition(_streamDelegatedApplyNull(&plain) == .applied)
  precondition(plain == nil)
}

// MARK: - Dynamic values

// Parsing into StreamValue is left to host tests: its number route pulls in `strtod`.
func checkStreamValue() {
  let elements: StreamValue = [1, 2.5, true, nil, [7]]
  precondition(elements[0]?.intValue == 1)
  precondition(elements[1]?.doubleValue == 2.5)
  precondition(elements[2] == .bool(true))
  precondition(elements[3]?.isNull == true)
  precondition(elements[4]?[0] == .int(7))
  precondition(elements[5] == nil)
  precondition(elements.arrayValue?.count == 5)
}

// MARK: - Base64

func parseBase64(_ payload: StaticString, chunk: Int) -> (StreamBase64Data, StreamSinkFailure?) {
  var value = StreamBase64Data()
  let failure = withUnsafeMutablePointer(to: &value) { storage in
    var sink = ConversionSmokeSink(
      root: UnsafeMutableRawPointer(storage),
      schema: StreamBase64Data.streamSchema
    )
    var parser = JSONParser()
    payload.withUTF8Buffer { input in
      do throws(JSONParsingError) {
        var index = 0
        while index < input.count {
          let count = min(chunk, input.count - index)
          try parser.parse(UnsafeBufferPointer(rebasing: input[index..<index + count]), into: &sink)
          index += count
        }
        try parser.finish(into: &sink)
      } catch {
        precondition(sink.streamFailure != nil)
      }
    }
    return sink.streamFailure
  }
  return (value, failure)
}

func checkBase64() {
  for chunk in [Int.max, 3, 1] {
    let (value, failure) = parseBase64(#""Zm9vYmE=" "#, chunk: chunk)
    precondition(failure == nil)
    precondition(
      StreamBase64Data(streamPartial: value) == StreamBase64Data([0x66, 0x6F, 0x6F, 0x62, 0x61])
    )
    precondition(parseBase64(#""Zg==Zg==" "#, chunk: chunk).1?.reason == .conversionFailed)
  }
}

// MARK: - Schema cache

// Embedded Swift has no metatype identity, so a read by type builds every time; an entry, which
// is what a generated concrete `Partial` reads through, publishes what it builds once.
func checkSchemaCache() {
  let entry = StreamSchemaCache.shared.entry(for: Int.self) { StreamSchema(shape: .scalar) }
  let first = entry.schema
  precondition(entry.schema === first)

  let a = StreamSchemaCache.shared.schema(for: Int.self) { StreamSchema(shape: .scalar) }
  let b = StreamSchemaCache.shared.schema(for: Int.self) { StreamSchema(shape: .scalar) }
  precondition(a !== b)
  precondition(StreamSchemaCache.shared.count == 0)
}

// Must specialize without dynamic casts or String fallback; compares bit patterns for -0.0.
@inline(never)
func checkFastFloat<T: StreamFastFloatConvertible>(
  _ type: T.Type, magnitude: UInt64, exponent: Int, negative: Bool, expected: T
) {
  let value = T.streamConvertDecimal(magnitude: magnitude, exponent: exponent, negative: negative)
  precondition(value != nil)
  precondition(value!.sign == expected.sign)
  precondition(value!.exponentBitPattern == expected.exponentBitPattern)
  precondition(value!.significandBitPattern == expected.significandBitPattern)
}

@main
struct EmbeddedSmoke {
  static func main() {
    checkFastFloat(
      Double.self, magnitude: 314_159_265_358_979, exponent: -14,
      negative: false, expected: 3.14159265358979
    )
    checkFastFloat(
      Float.self, magnitude: 314_159_265_358_979, exponent: -14,
      negative: false, expected: Float(bitPattern: 0x4049_0FDB)
    )
    #if !((os(macOS) || targetEnvironment(macCatalyst)) && arch(x86_64))
      if #available(macOS 11.0, iOS 14.0, tvOS 14.0, watchOS 7.0, *) {
        checkFastFloat(
          Float16.self, magnitude: 314_159_265_358_979, exponent: -14,
          negative: false, expected: Float16(bitPattern: 0x4248)
        )
      }
    #endif
    checkFastFloat(
      Double.self, magnitude: 0, exponent: Int.min,
      negative: true, expected: Double(bitPattern: 1 << 63)
    )
    checkCompletedConversions()
    checkDelegatedRoutes()
    checkSchemaCache()
    checkBase64()
    checkStreamValue()
    let payload: StaticString = """
      {"id":4217,"name":"Blob","tags":["a","b"],"active":true,"score":-1.5e2,\
      "address":{"city":"Brooklyn"},"missing":null}
      """

    withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 512) { buffer in
      let whole = parse(payload, chunk: Int.max, buffer: buffer)

      precondition(whole.objects == 2)
      precondition(whole.arrays == 1)
      precondition(whole.keys == 8)
      precondition(whole.strings == 4)
      precondition(whole.numbers == 2)
      precondition(whole.booleans == 1)
      precondition(whole.nulls == 1)

      for chunk in [7, 3, 1] {
        let split = parse(payload, chunk: chunk, buffer: buffer)
        precondition(split.objects == whole.objects)
        precondition(split.arrays == whole.arrays)
        precondition(split.keys == whole.keys)
        precondition(split.strings == whole.strings)
        precondition(split.numbers == whole.numbers)
        precondition(split.booleans == whole.booleans)
        precondition(split.nulls == whole.nulls)
        precondition(split.keyWordChecksum == whole.keyWordChecksum)
        precondition(split.stringByteChecksum == whole.stringByteChecksum)
        precondition(split.magnitudeSum == whole.magnitudeSum)
      }

      // `_openValue` for a new key is left to host tests: Embedded Swift lacks Unicode normalization symbols.
      let dictionary = StreamDictionary<Int>()
      precondition(dictionary.isEmpty)

      precondition(Reading(streamPartial: 12)?.meters == 12)
      precondition(Reading(streamPartial: nil)?.meters == nil)
      precondition(Reading(orInitial: nil).meters == 0)
      precondition(Reading(orInitial: 12).meters == 12)

      precondition(Nested(streamPartial: .some(nil))?.inner?.meters == nil)
      precondition(Nested(streamPartial: .some(.some(3)))?.inner?.meters == 3)
      precondition(Nested(streamPartial: .some(.none))?.inner?.meters == nil)
      precondition(Nested(orInitial: nil).inner?.meters == nil)

      var rejected = false
      withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 128) { scratch in
        var parser = JSONParser(buffer: scratch)
        var sink = SmokeSink()
        let bad: StaticString = #"{"a":1,}"#
        // `try?` rather than `catch`: an untyped catch binds `any Error`, which Embedded Swift rejects.
        bad.withUTF8Buffer { input in
          if (try? parser.parse(input, into: &sink)) == nil {
            rejected = true
            return
          }
          if (try? parser.finish(into: &sink)) == nil {
            rejected = true
          }
        }
      }
      precondition(rejected)
    }
  }
}
