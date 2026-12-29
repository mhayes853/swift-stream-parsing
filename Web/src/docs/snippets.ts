// Each snippet is copied from README.md; sources.test.ts fails if one stops matching it.

export const INSTALL = `dependencies: [
  .package(
    url: "https://github.com/mhayes853/swift-stream-parsing",
    from: "0.5.0",
    // You can omit the traits if you don't need any of them.
    traits: ["SwiftCollections"]
  ),
]`;

export const PRODUCT = `.product(name: "StreamParsing", package: "swift-stream-parsing")`;

export const QUICK_START = `import StreamParsing

@StreamParseable
struct Profile {
  var id: Int
  var name: String
  var isActive: Bool
}

let json = """
{
  "id": 4,
  "name": "Blob",
  "isActive": true
}
"""

let partials: [Profile.Partial] = try json.utf8
  .partials(of: Profile.self, from: .json())

for partial in partials {
  print(partial)
}`;

export const STREAMING = `var stream = PartialsStream<Profile>(from: .json())
for chunk in chunks {
  try stream.next(chunk)
  render(stream.current)            // a \`Profile.Partial\` snapshot
}
let profile = try stream.finish()  // a \`Profile\`; throws \`incompleteValue\` if a member is missing`;

export const FINISH_PARTIAL =
  'let filled = Profile(orInitial: try stream.finishPartial())  // `""`, `0`, `false` for the gaps';
