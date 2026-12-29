import StreamParsing

// `String.Partial` is a `StreamString`, so `PartialsStream<String>` writes into that. A stream over
// this type writes into `String` storage instead, which is how a member of a type declared
// `@StreamParseable(partialStrings: .string)` is stored.
struct SwiftStringStorage: StreamParseable {
  typealias Partial = String

  var value: String

  var streamPartialValue: String { self.value }

  init(value: String) {
    self.value = value
  }

  init?(streamPartial: String) {
    self.value = streamPartial
  }

  init(orInitial partial: String) {
    self.value = partial
  }
}
