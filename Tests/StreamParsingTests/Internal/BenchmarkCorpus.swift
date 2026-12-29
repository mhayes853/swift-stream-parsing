import Foundation

// Read directly from `Benchmarks/` to avoid a package dependency; returns `nil` so callers fail
// loudly via `#require` if missing.
func streamBenchmarkCorpus(_ name: String) -> [UInt8]? {
  let file = name.hasSuffix(".json") ? name : "\(name).json"
  switch file {
  case "canada.json": return StreamBenchmarkCorpora.canada
  case "citm_catalog.json": return StreamBenchmarkCorpora.citmCatalog
  case "github_events.json": return StreamBenchmarkCorpora.githubEvents
  case "gsoc-2018.json": return StreamBenchmarkCorpora.gsoc2018
  case "llm_message.json": return StreamBenchmarkCorpora.llmMessage
  case "mesh.json": return StreamBenchmarkCorpora.mesh
  case "twitter.json": return StreamBenchmarkCorpora.twitter
  case "twitterescaped.json": return StreamBenchmarkCorpora.twitterEscaped
  default: return streamReadBenchmarkCorpus(file)
  }
}

private enum StreamBenchmarkCorpora {
  static let canada = streamReadBenchmarkCorpus("canada.json")
  static let citmCatalog = streamReadBenchmarkCorpus("citm_catalog.json")
  static let githubEvents = streamReadBenchmarkCorpus("github_events.json")
  static let gsoc2018 = streamReadBenchmarkCorpus("gsoc-2018.json")
  static let llmMessage = streamReadBenchmarkCorpus("llm_message.json")
  static let mesh = streamReadBenchmarkCorpus("mesh.json")
  static let twitter = streamReadBenchmarkCorpus("twitter.json")
  static let twitterEscaped = streamReadBenchmarkCorpus("twitterescaped.json")
}

private func streamReadBenchmarkCorpus(_ file: String) -> [UInt8]? {
  let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
  let url = root.appendingPathComponent("Benchmarks/StreamParsingBenchmarks/Resources/\(file)")
  guard let data = try? Data(contentsOf: url) else { return nil }
  return [UInt8](data)
}
