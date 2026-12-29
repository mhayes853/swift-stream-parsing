# Benchmarks

A separate SwiftPM package because `ordo-one/benchmark` requires a higher minimum deployment
target than `swift-stream-parsing` supports, and SwiftPM applies platform requirements
package-wide rather than per-target.

## Running the suite

From the repository root on macOS, build once after source changes. Run one selection at a time.

```sh
./Benchmarks/bench build
./Benchmarks/bench routine
./Benchmarks/bench compare
./Benchmarks/bench all
```

| Selection | Use | Coverage |
| --- | --- | --- |
| `routine` | Regression checks after changes | Raw and Partial controls, boundary cases, StreamParsing decode and observed streams |
| `compare` | Cross-library results | All E2E decodes and one E2E stream schedule per payload, plus reads every 16 chunks on two |
| `all` | Exhaustive checks | Every registered row, including synthetic shapes and latency diagnostics |

Inspect a selection with `./Benchmarks/bench list compare`. Run a focused measurement with
`./Benchmarks/bench run 'Real Twitter - bulk.*'`. Each regex matches the whole row name.
The driver checks that each expected row returned and retries missing rows. Repeat a sweep if
a recovered row affects a decision, because its position in the batch can affect throughput.

SwiftPM's benchmark plugin also supports stored baselines.

```sh
swift package --package-path Benchmarks --allow-writing-to-package-directory benchmark baseline update <name>
swift package --package-path Benchmarks benchmark baseline compare <name>
```

Set `STREAM_PARSING_COLLISION_REPORT=1` on `benchmark list` to replay `StreamDictionary`'s table
growth over the dynamic-key maps in CITM catalog and GSoC 2018. The report separates occupied
buckets visited while proving an insertion absent from those visited while placing entries and
rebuilding the table.

## What is measured, and what is not

Everything here runs against shipped code. Strategy comparisons that chose an implementation are
recorded in `PROGRESSION.md` with their tables and then deleted, because a prototype kept
past its decision drifts away from the thing it was supposed to be a control for. For example,
`NumberParseBenchmarks.swift` held six private re-implementations of the number parse, none of
which called the shipped scanners by the time it was removed, and the original key lookup suite
held six prototype tables against the one that shipped.

Not everything worth pinning is a benchmark. Nesting depth and buffer capacity are measured here
*and* pinned in `DepthLimitTests` and `BufferCapacityTests`; concurrency and malformed input are
tests only (`ConcurrentParsingTests`, `ErrorOffsetTests`, `AdversarialConformanceTests`), since
what matters about them is whether they are correct, not how fast they are wrong.

## Groups

| prefix | what it covers |
| --- | --- |
| `Fast` | the sink interface over synthetic payload shapes, bulk / 64 B / byte by byte |
| `Real` | Raw events, Partial values and dynamic trees on real payloads |
| `E2E decode` | a whole document to the same ordinary Swift model, through this library, `JSONDecoder` and swift-yyjson |
| `E2E stream` | a document in pieces, with scheduled observations and a final Swift model |
| `API` | `PartialsStream` views/snapshots and public async partial sequences |
| `Stream` | the convenience layer: snapshots, views, chunk sizes |
| `Scaling` | the same shape at 10 and 400 users |
| `Retention` | what holding partial states costs |
| `Dictionary` | `StreamDictionary` end to end, by key count |
| `Keys` | `StreamDictionary`'s two lookup routes in isolation |
| `Depth` | the frame spine, at 16 and 63 levels |
| `Schema` | key matching against a 48 member type |
| `Buffer` | `bufferCapacity` away from its default, and the parser's own malloc |
| `Boundary` | chunk sizes that land inside tokens rather than between them |
| `Numbers` | number token shapes through the real parser |
| `Typed shape` | one `PartialSink` route per synthetic payload, each with a raw counting control |
| `Layer` | one payload and one chunking through the null sink, `PartialSink`, and `PartialsStream` |
| `Leaf`, `String values`, `Fixed array`, `Parseable enum` | the container and element types, end to end |

## Reading the results

Use the **p50** column for published results. The p0 throughput sample is useful for optimization
diagnostics. Payload rates count each original input byte once, including skipped subtrees.
Units are decimal MB/s, or kB/s for E2E streaming to preserve rates below 1 MB/s in integer
histograms. Wall time covers a complete iteration. Use the same build and machine for comparisons.

`Real … - bulk` measures **Raw** events delivered to a counting sink.
`Real … - bulk discarding` measures **Partial** storage. It keeps the final partial
and discards intermediate updates.
The partial can be faster because its schema lets the parser skip undeclared subtrees.

**To compare libraries, read the `E2E decode` rows.** Each decoder is given the same `Data` and has
to produce an equal value of the same type. A row's `setup` checks that before timing it.
StreamParsing converts with `init(orInitial:)` to match the Codable defaults for absent members.
Input preparation and validation run outside the timer. Each parse starts with a fresh stream.
The one-shot Foundation and swift-yyjson decoders are reused.

All throughput rows use the same timing metrics. Opt in to counts separately. The allocation
build lives in `.build-allocations` because even a disabled interposer changes allocation sizes.
Use only the counts from diagnostic runs.

```sh
BENCH_ARC=1 ./Benchmarks/bench run 'Real Twitter - bulk discarding'
BENCH_ALLOCATIONS=1 ./Benchmarks/bench build
BENCH_ALLOCATIONS=1 ./Benchmarks/bench run 'Real Twitter - bulk discarding'
```

When upgrading an old interposed build, if SwiftPM reports a missing `MallocInterposerC`
module, run `swift package --package-path Benchmarks clean` once and rebuild.

### Streaming comparison

The stream receives slices of 1–32 bytes (SplitMix64, seed 1), like model tokens, or 1,400
bytes, about one network packet. The `view` consumer borrows the current value after a chunk.
The `snapshot` consumer reads a copy and keeps it through the next write.

`compare` runs each payload under one arrival, reading after every chunk. The Qwen documents
arrive in 1–32 byte slices and the rest in 1,400-byte slices. `Average update (ns)` divides the
time for a whole document, including its final model, by the number of observations. Use it to
compare documents of different sizes. The workspace edit and structured response rows also run
with a read every 16 chunks. Both schedules include the final chunk exactly once.

[PartialJSONDecoder](https://github.com/mattt/PartialJSONDecoder) appends every chunk to `Data`
and decodes the accumulated prefix at each observation. Buffer growth, repair and decoding are
timed. Intermediate Decodable models have optional fields throughout. The last decode produces
the ordinary model directly. It rejects a prefix that ends inside a UTF-8 character, so the
harness holds back the unfinished character. Its time grows with the square of the document.
Rows where one pass takes longer than a minute are left out: Canada, CITM catalog, GSoC 2018
and Mesh. Twitter is left out because version 1.0.2 fails on it. It walks the text by
`Character`, and one string starts with U+FF9F, which joins the opening quote into one
`Character`. On documents over 500 kB it runs without warmup, and one pass fills the
measurement window.

LLM message, workspace edit and structured response have further rows outside `compare`: the
other arrival, a `no reads` control that just feeds the stream, and `latency` rows that time
individual 1,400-byte updates. Smaller updates last only a few clock ticks.

Setup compares one field at each observation, including missing values: the length of the newest
tweet, content block, edit or repository name, or the number of elements so far. A failed
prefix decode fails the row. The final model must equal Foundation's decode. These checks cover
the observed fields on these specific cuts. They don't imply identical handling of arbitrary
incomplete JSON.

The separate `Real … - 16KB chunks` rows only run on documents larger than one chunk.

## Payloads

Synthetic payloads are generated in `Payloads.swift`. `Resources/` holds the real ones:
`twitter.json`, `canada.json`, `citm_catalog.json`, `gsoc-2018.json`, `github_events.json` and
`twitterescaped.json` come from
[yyjson_benchmark](https://github.com/ibireme/yyjson_benchmark/tree/master/data/json), which is
the corpus comparable parsers publish against, so these numbers can be read next to somebody
else's at the level of input shape. The numbers are not direct parser shoot-out results: the raw
rows stream events into a counting sink and the convenience rows materialize Swift partials,
whereas commonly published yyjson and simdjson results generally build or query their own data
representations. `twitterspaced.json` is `twitter.json` re-serialised with Python's default
`json.dumps` (`", "` and `": "` separators, no indentation, `ensure_ascii=False`): the shape most
tool-call output arrives in, where every whitespace run outside a string is exactly one byte.

`llm_message.json` is an assistant message of long escaped markdown, fenced code and tool-use
objects. `Payloads.swift` also generates realistic Qwen 3 structured outputs: the canonical JSON
inside small and medium `<tool_call>` elements, plus a direct structured response. These exercise
the workload the convenience layer exists for at sizes below the 1 MB stress message.
