import CustomDump
import Testing

import StreamParsing
import StreamParsingCore

// Every concurrent parse of a type shares one schema reference. This cannot prove the absence of a
// race, but a schema mutated or torn by a concurrent parse would break the results. TSan makes the
// claim stronger: `swift test --sanitize=thread --filter "Concurrent parsing tests"`.
@Suite
struct `Concurrent parsing tests` {
  private static func payload(_ index: Int) -> [UInt8] {
    let users = (0..<16)
      .map { #"{"id":\#(index * 100 + $0),"name":"User \#($0)","email":"u\#($0)@example.com"}"# }
      .joined(separator: ",")
    return Array("{\"users\":[\(users)],\"total\":\(index)}".utf8)
  }

  // Parsed alone, before any of the concurrent parses start. Compared as rendered literals because
  // the generated `Partial` is not `Equatable`, and a `String` can cross a task boundary.
  private static func expected(_ index: Int) throws -> String {
    swiftLiteral(try Self.parse(Self.payload(index), chunk: .max))
  }

  private static func parse(_ bytes: [UInt8], chunk: Int) throws -> ConcurrentUserList.Partial {
    var stream = PartialsStream(initialValue: ConcurrentUserList.Partial(), from: .json())
    var index = 0
    while index < bytes.count {
      let end = Swift.min(index + chunk, bytes.count)
      try stream.next(bytes[index..<end])
      index = end
    }
    return try stream.finish()
  }

  @Test
  func `The same type parses correctly on many tasks at once`() async throws {
    let expected = try (0..<64).map { try Self.expected($0) }

    let results = await withTaskGroup(of: (Int, String?).self) { group in
      for index in 0..<64 {
        group.addTask {
          var last: String?
          for _ in 0..<32 {
            last = (try? Self.parse(Self.payload(index), chunk: 7)).map { swiftLiteral($0) }
          }
          return (index, last)
        }
      }
      var collected = [Int: String?]()
      for await (index, value) in group { collected[index] = value }
      return collected
    }

    expectNoDifference(results.count, 64)
    for index in 0..<64 {
      expectNoDifference(results[index] ?? nil, expected[index])
    }
  }

  // In bulk rather than in chunks, so nothing but the shared schema is between the tasks.
  @Test
  func `Concurrent bulk parses agree with a serial one`() async throws {
    let expected = try Self.expected(1)

    await withTaskGroup(of: Bool.self) { group in
      for _ in 0..<128 {
        group.addTask {
          (try? Self.parse(Self.payload(1), chunk: .max)).map { swiftLiteral($0) } == expected
        }
      }
      for await ok in group { expectNoDifference(ok, true) }
    }
  }

  // The view path reaches through the same schema the parse is driving.
  @Test
  func `Views read safely while other tasks parse the same type`() async throws {
    await withTaskGroup(of: Bool.self) { group in
      for index in 0..<32 {
        group.addTask {
          let bytes = Self.payload(index)
          var stream = PartialsStream(initialValue: ConcurrentUserList.Partial(), from: .json())
          for byte in bytes {
            guard (try? stream.next(byte)) != nil else { return false }
            stream.withView { blackHoleTotal($0.total?.value) }
          }
          return (try? stream.finish()).map { $0.total == index } ?? false
        }
      }
      for await ok in group { expectNoDifference(ok, true) }
    }
  }
}

@inline(never)
private func blackHoleTotal(_ value: Int?) {}

@StreamParseable
private struct ConcurrentUser: Equatable {
  var id: Int = 0
  var name: String = ""
  var email: String = ""
}

@StreamParseable
private struct ConcurrentUserList: Equatable {
  var users: [ConcurrentUser] = []
  var total: Int = 0
}
