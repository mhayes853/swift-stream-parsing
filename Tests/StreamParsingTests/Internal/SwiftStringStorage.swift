import StreamParsing

// Forces `String` storage instead of `StreamString`, matching `@StreamParseable(partialStrings: .string)`.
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
