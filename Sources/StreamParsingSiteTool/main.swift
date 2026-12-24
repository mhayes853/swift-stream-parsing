import Foundation

// Records `Web/generated/walkthrough.json`, the one generated file the site reads, by running the
// shipped parser. Run through `./Web/generate`.

func fail(_ message: String) -> Never {
  FileHandle.standardError.write(Data("error: \(message)\n".utf8))
  exit(1)
}

let arguments = CommandLine.arguments
let rawRoot = arguments.count > 1 ? arguments[1] : FileManager.default.currentDirectoryPath
let root = URL(fileURLWithPath: rawRoot).standardizedFileURL.path

func path(_ components: String...) -> String { ([root] + components).joined(separator: "/") }

try FileManager.default.createDirectory(
  atPath: path("Web", "generated"), withIntermediateDirectories: true)

let trace: WalkthroughTrace
do {
  trace = try WalkthroughRecorder.record(generatedAt: ISO8601DateFormatter().string(from: Date()))
} catch {
  fail("the walkthrough could not be recorded: \(error)")
}

let encoder = JSONEncoder()
encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
let object = try JSONSerialization.jsonObject(with: try encoder.encode(trace))
let out = path("Web", "generated", "walkthrough.json")
try Data((CompactJSON.render(object) + "\n").utf8).write(to: URL(fileURLWithPath: out))

let scenes = trace.steps.flatMap(\.scenes)
let kinds = Dictionary(grouping: scenes, by: \.kind).mapValues(\.count)
print(
  """
  walkthrough.json: \(trace.bytes.count) bytes in \(trace.chunks.count) chunks, \
  \(trace.steps.count) steps, \(trace.steps.reduce(0) { $0 + $1.calls.count }) sink calls, \
  \(scenes.count) scenes
    \(kinds.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
    \(trace.result)
  """)

let checks = trace.verified
let failed = [
  ("events", checks.events), ("states", checks.states), ("content", checks.content),
  ("scenes", checks.scenes), ("value", checks.value)
].filter { !$0.1 }.map(\.0)
if !failed.isEmpty {
  for step in trace.steps {
    for scene in step.scenes where !scene.verified {
      FileHandle.standardError.write(
        Data("  step \(step.index) (\(step.kind) \(step.label)): \(scene.kind) disagrees\n".utf8))
    }
  }
  fail("the walkthrough disagrees with the shipped parser on: \(failed.joined(separator: ", "))")
}
print("walkthrough: every step agrees with the shipped parser")

/// JSON with one member per line, except that an array of scalars stays on one line. The trace is
/// mostly sixteen-byte registers; printed one number per line it is ten times the size, and its
/// diff says nothing.
enum CompactJSON {
  static func render(_ value: Any, indent: Int = 0) -> String {
    let pad = String(repeating: " ", count: indent)
    let inner = String(repeating: " ", count: indent + 1)
    switch value {
    case let object as [String: Any]:
      if object.isEmpty { return "{}" }
      let members = object.keys.sorted().map { key in
        "\(inner)\(Self.string(key)): \(Self.render(object[key]!, indent: indent + 1))"
      }
      return "{\n" + members.joined(separator: ",\n") + "\n\(pad)}"
    case let array as [Any]:
      if array.isEmpty { return "[]" }
      if array.allSatisfy({ !($0 is [Any]) && !($0 is [String: Any]) }) {
        return "[" + array.map { Self.render($0) }.joined(separator: ",") + "]"
      }
      let elements = array.map { inner + Self.render($0, indent: indent + 1) }
      return "[\n" + elements.joined(separator: ",\n") + "\n\(pad)]"
    case let string as String:
      return Self.string(string)
    case let number as NSNumber:
      // A `Bool` arrives boxed as an `NSNumber` too; its ObjC type tells them apart. (Parsed JSON
      // numbers come back as `Int` or `Double`, never as the `Int8` that shares the code.)
      if String(cString: number.objCType) == "c" { return number.boolValue ? "true" : "false" }
      return number.stringValue
    case is NSNull:
      return "null"
    default:
      return "null"
    }
  }

  static func string(_ value: String) -> String {
    let data = try! JSONSerialization.data(
      withJSONObject: [value], options: [.withoutEscapingSlashes])
    return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
  }
}
