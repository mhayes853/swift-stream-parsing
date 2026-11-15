import CustomDump
import Foundation
import StreamParsing
import Testing

@Suite
struct `Parse Tests` {
  @StreamParseable
  struct Profile: Equatable {
    var id: Int
    var name: String
    var tags: [String]
  }

  private static let document = #"{"id":4,"name":"Blob","tags":["a","é"]}"#

  @Test
  func `Parses A Contiguous Document Into The Model`() throws {
    let profile = try Array(Self.document.utf8).parse(Profile.self, from: .json())
    expectNoDifference(profile, Profile(id: 4, name: "Blob", tags: ["a", "é"]))
  }

  // `String.UTF8View` has contiguous storage only for native strings, and a `LazySequence`
  // never does: this is the byte-at-a-time fallback inside `PartialsStream.next(_:)`.
  @Test
  func `Parses A Non Contiguous Sequence Into The Model`() throws {
    let bytes = Self.document.utf8.lazy.map { $0 }
    let profile = try bytes.parse(Profile.self, from: .json())
    expectNoDifference(profile, Profile(id: 4, name: "Blob", tags: ["a", "é"]))
  }

  @Test
  func `Infers The Type From The Result`() throws {
    let profile: Profile = try Data(Self.document.utf8).parse(from: .json())
    expectNoDifference(profile, Profile(id: 4, name: "Blob", tags: ["a", "é"]))
  }

  // Every split, including the ones inside "é"'s two bytes, so a chunk boundary inside a token
  // or a scalar is exercised by the chunked overload rather than only by `PartialsStream`.
  @Test
  func `Parses Chunks Split At Every Offset`() throws {
    let bytes = Array(Self.document.utf8)
    for split in 0...bytes.count {
      let chunks = [Array(bytes[..<split]), Array(bytes[split...])]
      let profile = try chunks.parse(Profile.self, from: .json())
      expectNoDifference(profile, Profile(id: 4, name: "Blob", tags: ["a", "é"]))
    }
  }

  @Test
  func `Throws Incomplete Value When A Member Is Missing`() throws {
    do {
      _ = try Array(#"{"id":4,"name":"Blob"}"#.utf8).parse(Profile.self, from: .json())
      Issue.record("parse accepted a document missing `tags`")
    } catch let error as StreamParsingError {
      expectNoDifference(error, .incompleteValue)
    }
  }

  @Test
  func `Parsing The Partial Keeps Missing Members`() throws {
    let partial = try Array(#"{"id":4,"name":"Blob"}"#.utf8).parse(
      Profile.Partial.self,
      from: .json()
    )
    expectNoDifference(partial.id, 4)
    expectNoDifference(partial.tags, nil)
    expectNoDifference(Profile(orInitial: partial), Profile(id: 4, name: "Blob", tags: []))
  }

  @Test
  func `Throws The Parser Error On A Truncated Document`() throws {
    #expect(throws: JSONParsingError.self) {
      _ = try Array(#"{"id":4,"na"#.utf8).parse(Profile.self, from: .json())
    }
  }

  @Test
  func `Throws The Parser Error On Trailing Content`() throws {
    #expect(throws: JSONParsingError.self) {
      _ = try Array("[1] [2]".utf8).parse([Int].self, from: .json())
    }
  }

  @Test
  func `Parses Scalars And Collections`() throws {
    expectNoDifference(try Array("42".utf8).parse(Int.self, from: .json()), 42)
    expectNoDifference(try Array(#""hi""#.utf8).parse(String.self, from: .json()), "hi")
    expectNoDifference(try Array("[1,2,3]".utf8).parse([Int].self, from: .json()), [1, 2, 3])
    expectNoDifference(
      try Array(#"{"a":1,"b":null}"#.utf8).parse([String: Int?].self, from: .json()),
      ["a": 1, "b": Int?.none]
    )
  }

  @Test
  func `Parses Async Bytes Into The Model`() async throws {
    let bytes = AsyncStream<UInt8> { continuation in
      for byte in Self.document.utf8 { continuation.yield(byte) }
      continuation.finish()
    }
    let profile = try await bytes.parse(Profile.self, from: .json())
    expectNoDifference(profile, Profile(id: 4, name: "Blob", tags: ["a", "é"]))
  }

  @Test
  func `Parses Async Chunks Into The Model`() async throws {
    let chunks = AsyncStream<[UInt8]> { continuation in
      continuation.yield(Array(#"{"id":4,"na"#.utf8))
      continuation.yield(Array(#"me":"Blob","tags":["a","\#u{e9}"]}"#.utf8))
      continuation.finish()
    }
    let profile: Profile = try await chunks.parse(from: .json())
    expectNoDifference(profile, Profile(id: 4, name: "Blob", tags: ["a", "é"]))
  }

  // Thrown on the chunk that provokes it: the second chunk is never requested.
  @Test
  func `Async Parse Throws Before The Sequence Ends`() async throws {
    let (chunks, continuation) = AsyncStream<[UInt8]>.makeStream()
    continuation.yield(Array("[1,@".utf8))
    await #expect(throws: JSONParsingError.self) {
      _ = try await chunks.parse([Int].self, from: .json())
    }
    continuation.finish()
  }

  @Test
  func `Async Parse Throws Incomplete Value When A Member Is Missing`() async throws {
    let chunks = AsyncStream<[UInt8]> { continuation in
      continuation.yield(Array(#"{"id":4}"#.utf8))
      continuation.finish()
    }
    await #expect(throws: StreamParsingError.incompleteValue) {
      _ = try await chunks.parse(Profile.self, from: .json())
    }
  }

  // A sequence that is not `Sendable`, iterated from the main actor: what the `#isolation`
  // parameter is for.
  @MainActor
  @Test
  func `Async Parse Accepts A Non Sendable Sequence`() async throws {
    let source = NonSendableChunks(chunks: [Array("[1,".utf8), Array("2]".utf8)])
    let values = try await source.parse([Int].self, from: .json())
    expectNoDifference(values, [1, 2])
  }
}

private final class NonSendableChunks: AsyncSequence {
  typealias Element = [UInt8]
  var chunks: [[UInt8]]

  init(chunks: [[UInt8]]) { self.chunks = chunks }

  struct AsyncIterator: AsyncIteratorProtocol {
    let source: NonSendableChunks
    mutating func next() async -> [UInt8]? {
      self.source.chunks.isEmpty ? nil : self.source.chunks.removeFirst()
    }
  }

  func makeAsyncIterator() -> AsyncIterator { AsyncIterator(source: self) }
}
