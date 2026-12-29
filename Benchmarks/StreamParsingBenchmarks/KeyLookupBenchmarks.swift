import Benchmark
import StreamParsingCore

// Span route mimics parser `_openValue` (allocates String on new keys only); String route mimics public subscript.

// MARK: - Storage

// Never freed, so no sample pays for the setup.
private func keyPointers(_ keys: [[UInt8]]) -> [UnsafeBufferPointer<UInt8>] {
  keys.map { key in
    let copy = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: key.count)
    _ = copy.initialize(fromContentsOf: key)
    return UnsafeBufferPointer(copy)
  }
}

@inline(__always)
private func withSpan<R>(_ key: UnsafeBufferPointer<UInt8>, _ body: (Span<UInt8>) -> R) -> R {
  body(Span(_unsafeElements: key))
}

// MARK: - Routes

private func buildBySpan(_ keys: [UnsafeBufferPointer<UInt8>]) -> StreamDictionary<Int> {
  var dictionary = StreamDictionary<Int>()
  for (value, key) in keys.enumerated() {
    withSpan(key) { span in
      dictionary._openValue(forKey: span, initial: value).assumingMemoryBound(to: Int.self)
        .pointee = value
    }
  }
  return dictionary
}

private func buildByString(_ keys: [UnsafeBufferPointer<UInt8>]) -> StreamDictionary<Int> {
  var dictionary = StreamDictionary<Int>()
  for (value, key) in keys.enumerated() {
    dictionary.updateValue(value, forKey: String(decoding: key, as: UTF8.self))
  }
  return dictionary
}

// MARK: - Benchmarks

private enum KeyShape: CaseIterable {
  case prefixed
  case diverse

  var label: String {
    switch self {
    case .prefixed: "prefixed"
    case .diverse: "diverse"
    }
  }

  func keys(_ count: Int) -> [[UInt8]] {
    switch self {
    case .prefixed: Payloads.countKeys(count, prefix: Payloads.shortKeyPrefix)
    case .diverse: Payloads.diverseKeys(count, from: 0)
    }
  }

  func absentKeys(_ count: Int) -> [[UInt8]] {
    switch self {
    case .prefixed: Payloads.countKeys(count, prefix: Payloads.shortKeyPrefix, from: count)
    case .diverse: Payloads.diverseKeys(count, from: count)
    }
  }
}

private let keyLookupCounts = [8, 512]

func keyLookupBenchmarks() {
  var configuration = Benchmark.defaultConfiguration
  configuration.maxDuration = .seconds(1)

  // The span route has no non-inserting probe, so a "miss" is an insert and `build` measures it.
  for shape in KeyShape.allCases {
    for count in keyLookupCounts {
      let present = keyPointers(shape.keys(count))
      var built = buildBySpan(present)

      Benchmark("Keys \(shape.label) span - build \(count)", configuration: configuration) { b in
        for _ in b.scaledIterations { blackHole(buildBySpan(present)) }
      }

      Benchmark("Keys \(shape.label) span - hit \(count)", configuration: configuration) { b in
        for _ in b.scaledIterations {
          for key in present {
            withSpan(key) { blackHole(built._openValue(forKey: $0, initial: 0)) }
          }
        }
      }
    }
  }

  for count in keyLookupCounts {
    let present = keyPointers(KeyShape.diverse.keys(count))
    let absent = keyPointers(KeyShape.diverse.absentKeys(count))
    let built = buildByString(present)

    Benchmark("Keys diverse String - build \(count)", configuration: configuration) { b in
      for _ in b.scaledIterations { blackHole(buildByString(present)) }
    }

    Benchmark("Keys diverse String - hit \(count)", configuration: configuration) { b in
      for _ in b.scaledIterations {
        for key in present { blackHole(built[String(decoding: key, as: UTF8.self)]) }
      }
    }

    Benchmark("Keys diverse String - miss \(count)", configuration: configuration) { b in
      for _ in b.scaledIterations {
        for key in absent { blackHole(built[String(decoding: key, as: UTF8.self)]) }
      }
    }
  }

  let longKeys = keyPointers(Payloads.countKeys(128, prefix: Payloads.longKeyPrefix))
  var longBuilt = buildBySpan(longKeys)

  Benchmark("Keys long span - build 128", configuration: configuration) { b in
    for _ in b.scaledIterations { blackHole(buildBySpan(longKeys)) }
  }

  Benchmark("Keys long span - hit 128", configuration: configuration) { b in
    for _ in b.scaledIterations {
      for key in longKeys {
        withSpan(key) { blackHole(longBuilt._openValue(forKey: $0, initial: 0)) }
      }
    }
  }

  let longStringBuilt = buildByString(longKeys)

  Benchmark("Keys long String - hit 128", configuration: configuration) { b in
    for _ in b.scaledIterations {
      for key in longKeys { blackHole(longStringBuilt[String(decoding: key, as: UTF8.self)]) }
    }
  }
}
