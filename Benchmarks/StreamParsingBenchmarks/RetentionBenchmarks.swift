import Benchmark
import Foundation
import StreamParsing

// The snapshot benchmarks drop each state before the next byte arrives, so copy on write never
// fires. These hold states, because the cost is decided by how long an application holds one rather
// than by how often it takes one.

@inline(never)
private func streamSnapshottingRetained<Value: StreamParseable>(
  _ bytes: [UInt8],
  window: Int,
  as type: Value.Type
) throws -> Value.Partial {
  var stream = PartialsStream<Value>(from: .json())
  var kept = [Value.Partial?](repeating: nil, count: max(window, 1))
  var taken = 0
  for byte in bytes {
    try stream.next(byte)
    kept[taken % window] = stream.current
    taken += 1
  }
  blackHole(kept.count)
  return try stream.finishPartial()
}

@inline(never)
private func streamSnapshottingAll<Value: StreamParseable>(
  _ bytes: [UInt8],
  as type: Value.Type
) throws -> Value.Partial {
  var stream = PartialsStream<Value>(from: .json())
  var kept = [Value.Partial]()
  kept.reserveCapacity(bytes.count)
  for byte in bytes {
    try stream.next(byte)
    kept.append(stream.current)
  }
  blackHole(kept.count)
  return try stream.finishPartial()
}

func retentionBenchmarks() {
  // The capacity-hinted mesh uses larger adaptive blocks: fewer allocations while parsing against
  // more elements copied when the retained window shares the active tail at a commit boundary.
  Benchmark("Retention Mesh - window 16") { benchmark in
    for _ in benchmark.scaledIterations {
      blackHole(
        try streamSnapshottingRetained(
          Payloads.mesh, window: 16, as: BenchmarkMesh.Partial.self
        )
      )
    }
  }

  Benchmark("Retention Mesh capacity hint - window 16") { benchmark in
    for _ in benchmark.scaledIterations {
      blackHole(
        try streamSnapshottingRetained(
          Payloads.mesh, window: 16, as: BenchmarkMeshCapacityHint.Partial.self
        )
      )
    }
  }

  for window in [4, 16, 64] {
    Benchmark("Retention 100 users - window \(window)") { benchmark in
      for _ in benchmark.scaledIterations {
        blackHole(
          try streamSnapshottingRetained(
            Payloads.userList, window: window, as: BenchmarkUserList.Partial.self
          )
        )
      }
    }
  }

  Benchmark("Retention 100 users - keep all") { benchmark in
    for _ in benchmark.scaledIterations {
      blackHole(try streamSnapshottingAll(Payloads.userList, as: BenchmarkUserList.Partial.self))
    }
  }

  // Separates the container's copies from the open element's own.
  Benchmark("Retention 8KB document - keep all") { benchmark in
    for _ in benchmark.scaledIterations {
      blackHole(try streamSnapshottingAll(Payloads.document, as: BenchmarkDocument.Partial.self))
    }
  }

  // The retained rows show the copy per divergence point, the discarding rows the scan and the key
  // materialisation.
  for count in Payloads.keyCounts {
    let payload = Payloads.countsByKeyCount[count]!

    Benchmark("Dictionary \(count) keys - discarding") { benchmark in
      for _ in benchmark.scaledIterations {
        blackHole(try streamDictionaryDiscarding(payload))
      }
    }

    Benchmark("Dictionary \(count) keys - keep all") { benchmark in
      for _ in benchmark.scaledIterations {
        blackHole(try streamSnapshottingAll(payload, as: BenchmarkCounts.Partial.self))
      }
    }

    Benchmark("Dictionary \(count) keys - window 16") { benchmark in
      for _ in benchmark.scaledIterations {
        blackHole(
          try streamSnapshottingRetained(payload, window: 16, as: BenchmarkCounts.Partial.self)
        )
      }
    }
  }

  Benchmark("Dictionary 128 long keys - discarding") { benchmark in
    for _ in benchmark.scaledIterations {
      blackHole(try streamDictionaryDiscarding(Payloads.countsLongKeys))
    }
  }
}

@inline(never)
private func streamDictionaryDiscarding(_ bytes: [UInt8]) throws -> BenchmarkCounts.Partial {
  var stream = PartialsStream(initialValue: BenchmarkCounts.Partial(), from: .json())
  for byte in bytes {
    try stream.next(byte)
  }
  return try stream.finishPartial()
}
