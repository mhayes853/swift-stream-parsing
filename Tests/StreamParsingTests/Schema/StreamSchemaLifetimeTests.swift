import StreamParsing
import Testing

@testable import StreamParsingCore

#if canImport(Dispatch)
  import Dispatch
#endif

// Pins two bugs in computed generic `streamSchema`: template leaks and full schema rebuilds per
// stream init.
@Suite
struct `Stream Schema Lifetime Tests` {
  @Test
  func `Distinct Element Types Get Distinct Schemas`() {
    #expect(StreamArray<Int>.streamSchema !== StreamArray<Double>.streamSchema)
    #expect(StreamArray<Int>.streamSchema !== StreamDictionary<Int>.streamSchema)
  }

  #if DEBUG && !hasFeature(Embedded)
    @Test
    func `Stream Init Reuses The Cached Schema`() throws {
      let schema = StreamArray<Int>.streamSchema
      _ = PartialsStream(initialValue: StreamArray<Int>(), from: .json())
      let before = _streamTemplateStorageCounts.total

      let iterations = 200
      for _ in 0..<iterations {
        var stream = PartialsStream(initialValue: StreamArray<Int>(), from: .json())
        try stream.next(Array("[1,2,3]".utf8))
        _ = try stream.finish()
      }

      #expect(StreamArray<Int>.streamSchema === schema)
      // Concurrent suites allocate templates for other element types, so assert bounded growth
      // rather than zero.
      let allocated = _streamTemplateStorageCounts.total - before
      #expect(
        allocated * 2 < iterations,
        "allocated \(allocated) templates over \(iterations) inits"
      )
    }
  #endif

  @Test
  func `Array Schema Frees Its Template When Released`() {
    weak var box: _StreamTemplateStorage?
    do {
      // Built directly rather than through the cache, so the schema really is released here.
      let schema = _streamArraySchema(Int.self, element: Int.streamArrayElementSchema)
      box = schema.templateOwner
      #expect(box != nil)
    }
    #expect(box == nil)
  }

  @Test
  func `Dictionary Schema Frees Its Template When Released`() {
    weak var box: _StreamTemplateStorage?
    do {
      let schema = _streamDictionarySchema(Int.self, value: Int.streamArrayElementSchema)
      box = schema.templateOwner
      #expect(box != nil)
    }
    #expect(box == nil)
  }

  @Test
  func `Optional Container Schemas Free Their Templates When Released`() {
    weak var arrayBox: _StreamTemplateStorage?
    weak var dictionaryBox: _StreamTemplateStorage?
    do {
      let array = _streamOptionalArraySchema(Int.self, element: Int.streamArrayElementSchema)
      let dictionary = _streamOptionalDictionarySchema(Int.self, value: Int.streamArrayElementSchema)
      arrayBox = array.templateOwner
      dictionaryBox = dictionary.templateOwner
      #expect(arrayBox != nil)
      #expect(dictionaryBox != nil)
    }
    #expect(arrayBox == nil)
    #expect(dictionaryBox == nil)
  }
}

@Suite
struct `Stream Lock Tests` {
  #if canImport(Dispatch) && !hasFeature(Embedded)
    @Test
    func `Stream Lock Protects Generic State Across Threads`() {
      let iterations = 10_000
      let value = _StreamLock(0)

      DispatchQueue.concurrentPerform(iterations: iterations) { _ in
        value.withLock { $0 += 1 }
      }

      #expect(value.withLock { $0 } == iterations)
    }
  #endif
}
