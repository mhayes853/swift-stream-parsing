// swift-tools-version: 6.3

import PackageDescription

// The benchmark suite lives in its own package because `ordo-one/benchmark` requires a
// higher minimum deployment target than `swift-stream-parsing` itself supports, and SwiftPM
// applies platform requirements package-wide rather than per-target.
let package = Package(
  name: "swift-stream-parsing-benchmarks",
  platforms: [.macOS(.v14)],
  traits: [.trait(name: "AllocationCounts")],
  dependencies: [
    // Named explicitly: a path dependency's identity defaults to its directory name, which
    // breaks the build from a git worktree whose directory is not called swift-stream-parsing.
    .package(name: "swift-stream-parsing", path: "..", traits: ["LifetimeView", "Foundation"]),
    // Even with counters off, the malloc interposer changes the layout of every allocation.
    .package(
      url: "https://github.com/ordo-one/benchmark", from: "1.36.2",
      traits: [
        "RuntimeInterposer",
        .trait(name: "MallocInterposer", condition: .when(traits: ["AllocationCounts"]))
      ]
    ),
    .package(url: "https://github.com/mattt/PartialJSONDecoder.git", from: "1.0.2"),
    .package(url: "https://github.com/mattt/swift-yyjson.git", from: "0.6.0")
  ],
  targets: [
    // Models parsed from `StreamParsingBenchmarks` across a module boundary, the way a library
    // user's models are. See `CrossModuleModels.swift`.
    .target(
      name: "StreamParsingBenchmarkModels",
      dependencies: [
        .product(name: "StreamParsing", package: "swift-stream-parsing")
      ],
      path: "StreamParsingBenchmarkModels",
      swiftSettings: [.enableExperimentalFeature("Lifetimes")]
    ),
    .executableTarget(
      name: "StreamParsingBenchmarks",
      dependencies: [
        "StreamParsingBenchmarkModels",
        .product(name: "StreamParsing", package: "swift-stream-parsing"),
        .product(name: "StreamParsingCore", package: "swift-stream-parsing"),
        .product(name: "Benchmark", package: "benchmark"),
        .product(name: "PartialJSONDecoder", package: "PartialJSONDecoder"),
        .product(name: "YYJSON", package: "swift-yyjson")
      ],
      path: "StreamParsingBenchmarks",
      resources: [.copy("Resources")],
      swiftSettings: [
        .define("STREAM_PARSING_BENCHMARKS"),
        .enableExperimentalFeature("Lifetimes")
      ],
      plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
    )
  ],
  swiftLanguageModes: [.v6]
)
