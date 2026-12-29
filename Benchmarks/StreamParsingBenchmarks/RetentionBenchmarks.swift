import Benchmark
import Foundation
import StreamParsing

// Holds snapshots across subsequent bytes so copy-on-write fires, unlike the discarding snapshot rows.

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
  // Capacity-hinted mesh uses larger blocks: fewer parse allocations vs larger tail copies on COW.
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

  Benchmark("Retention 8KB document - keep all") { benchmark in
    for _ in benchmark.scaledIterations {
      blackHole(try streamSnapshottingAll(Payloads.document, as: BenchmarkDocument.Partial.self))
    }
  }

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
