# Progression

The record of every experiment run on the parser and its typed layer, landed and rejected, in
the order they were run. It begins with the rewrite of the parsing core around a push based sink
interface, which replaced the key path handler registration system (targets at the time: ~300
MB/s through the fast interface for chunked input, 30–60 MB/s byte by byte, and the whole core
usable from Embedded Swift), and continues through every change measured since.

Numbers were measured on arm64 (M1 Pro) unless a section says otherwise; the API-layer
evaluations at the end were run on x86_64 Linux. Where a decision went against intuition, the
measurement that settled it is recorded, because several of them are counterintuitive enough to
be re-litigated otherwise. A verdict goes in the section title (`Landed: …` / `Rejected: …`).

Each entry is kept brief: what changed, the verdict, the headline numbers and the tables that
measured it. The longer write-ups each entry was condensed from are in this file's git history
(as `NEW_ARCHITECTURE.md` before 2026-11-09).

Every section opens with the day it was recorded. Those dates come from git: each is the first
revision of this log (or, for the evaluations at the end, of the file they were first written in)
that contained the section. A section that was moved here from elsewhere, such as the design notes
relocated from source comments, is dated by the move, so its experiment may be older.

---

## Why

*Recorded 2026-08-11.*

The library started at **2.5–3.5 MB/s**, and profiling found the cost was not where it looked:

| assumption | reality |
| --- | --- |
| Key paths are the bottleneck | At ~800 cycles/byte, dispatch is single digit percent. |
| Branch misprediction matters | A naive byte-at-a-time switch already runs at 1520 MB/s, 5× the target. |
| Per-byte function calls are expensive | 0.28 ns/byte. The mode switch is another 0.35. |
| Copying a `Partial` per byte is expensive | CoW makes it O(top-level refcounted fields); ~1% difference. |

What actually cost: one malloc per byte of string content (the buffer was at refcount two at the
moment of the append), unspecialized generic `Sequence` iteration in `parse(bytes:)` (~2 mallocs
per byte cross module), and read-modify-write of whole subtrees through the computed
`\.currentElement` key path.

---

## Design decisions

*Recorded 2026-08-11.*

### Fast interface: a token granular sink

*Recorded 2026-08-11.*

`StreamParseSink` receives events carrying borrowed `Span<UInt8>` and is format agnostic. Sink
methods do not throw (a sink records a failure and the parser reads it once per chunk; measured
2–5%); schema apply closures return a bool to separate an unknown key from a type mismatch, which
measured within noise. Each token has one form (`stringBegin`/`stringChunk`/`stringEnd`, keys
always whole), and escapes are decoded to UTF-8 in the parser so no `Unicode.Scalar` or `String`
reaches the sink.

### Runs, not bytes

*Recorded 2026-08-11.*

The parser finds the next byte needing attention and hands everything before it over in one
piece. Scan strategy, MB/s over an 8 KB corpus:

| run length | 4 | 16 | 64 | 4096 |
| --- | --- | --- | --- | --- |
| scalar | 1401 | 1480 | 1528 | 1548 |
| SWAR | 940 | 2373 | 5730 | 9817 |
| **SIMD16** | **2476** | **7469** | **12770** | **21411** |
| SIMD32 | 1680 | 2987 | 9201 | 18480 |

SIMD16 wins at every run length; SWAR is unused, and SIMD32 lowers to two operations plus a
recombine on 128-bit NEON. simdjson style structural bitmaps measured slower (byte + table 3788
MB/s, SWAR bitmap 1611, SIMD16 bitmap 2824) because structurals are 20–25% of token dense JSON.

### Whitespace: one compare in front of the run scan

*Recorded 2026-08-16.*

Whitespace outside strings varies by document:

| document | whitespace | runs | 1 byte | ≥ 16 bytes |
| --- | ---: | ---: | ---: | ---: |
| canada | 0% | 0 | – | – |
| llm_message | 17% | 0 | – | – |
| github_events | 19% | 2526 | 45% | 0% |
| gsoc-2018 | 19% | 41713 | 45% | 0% |
| twitter | 26% | 28826 | 46% | 2% |
| citm_catalog | 71% | 76337 | 34% | 59% |

The shipped form is one inline `<= 0x20` compare, with the SIMD16 scan out of line. The variants
below (p50 MB/s against the control) show the inlined body costing escape-heavy rows 18–35% on code
that never runs there:

| variant | citm | twitter | twitterescaped | unicode escapes |
| --- | ---: | ---: | ---: | ---: |
| vector body inlined | +22% | +7% | −18% | −35% |
| one byte run peeled inline | +20% | +8% | −18% | −34% |
| **shipped: one compare, then out of line** | **+21%** | **+7%** | **−1%** | **−2%** |

The one-byte peel was dropped for re-triggering that cliff. A width test keeps byte-fed input off
the vector body (it cost byte-fed `twitter` 20%), and a scalar loop behind the same early-out lost
2–5% everywhere.

### The parse loop is a dispatcher, and a structural byte costs a call

*Recorded 2026-08-17.*

`parse` is a thin dispatcher that calls out to a function per token class, so each structural
byte cost a call, return and re-entry. `consumeStructuralRun` keeps looping while the state stays
structural, with the structural `State` cases ordered first. The `@inline` attributes are load
bearing: unforced, the optimizer inlined the run loop into `parse` and still called
`consumeStructural` per byte (function sizes in bytes):

| | HEAD | unforced | forced |
| --- | ---: | ---: | ---: |
| `parse` | 1284 | 1424 | **1252** |
| `consumeStructural` | 1044 | 1064 | **0** |
| `consumeStructuralRun` | – | 0 | **1240** |

Measured against controls on either side:

| document | before | after | Δ |
| --- | ---: | ---: | ---: |
| citm_catalog | 1211 | 1425 | +16 to +20% |
| canada | 679 | 776 | +14 to +15% |
| twitter | 808 | 911 | +10 to +16% |
| github_events | 962 | 1073 | +11 to +13% |
| gsoc-2018 | 2134 | 2187 | +2 to +4% |
| twitterescaped | 473 | 501 | +3 to +10% |
| llm_message | 1640 | 1646 | ±1% |

Corpus aggregate 1071 → 1181 MB/s (+10.2%). Byte-fed pretty printed users and unicode escaped
string lose 7–8%, but real-corpus byte-fed rows gain, so it was kept.

### The run loop subsumes the transition it would have been fused with

*Recorded 2026-08-17.*

Fusing the colon after a key into `consumeStringRun` was built and moved the aggregate from 1187
to 1188 MB/s: the run loop already coalesces `:` with the value's opening quote, so the fusion
added a compare and removed no call. Byte-fed rows lost 3–6%. The rule recorded: a fusion only pays
if it consumes everything structural before the next non-structural token.

### Fusing the comma, which does pass that test

*Recorded 2026-08-17.*

`fuseAfterValue` consumes `,`, the following whitespace and the next value's first byte at the
two sites a value closes (`consumeStringRun`, `consumeNumber`). Covering objects only cost
`canada` 3.8%; covering objects and arrays was kept:

| document | control | objects only | objects + arrays |
| --- | ---: | ---: | ---: |
| canada | 780 | 750 (−3.8%) | **843 (+8.1%)** |
| citm_catalog | 1421 | 1497 (+5.3%) | 1483 (+4.4%) |
| gsoc-2018 | 2273 | 2425 (+6.6%) | 2335 (+2.7%) |
| github_events | 1081 | 1198 (+10.1%) | 1115 (+3.1%) |
| twitter | 908 | 963 (+6.8%) | 952 (+4.8%) |
| twitterescaped | 500 | 518 (+3.6%) | 513 (+2.6%) |
| llm_message | 1647 | 1744 (+6.2%) | 1635 (−0.7%) |
| **aggregate** | **1190** | **1214 (+2.0%)** | **1246 (+4.7%)** |

`parse` stays 1252 bytes; the growth lands in the already out-of-line `consumeStringRun` and
`consumeNumber`. Byte-fed rows pay 2–6%; 16 KB streaming tracks bulk.

### Escapes decoded in the string run

*Recorded 2026-08-17.*

When a whole escape is in the chunk, `consumeStringRun` decodes it and keeps scanning;
`streamHexQuad` decodes the four hex digits as one `SIMD4<UInt8>`.

| document | before | after | Δ |
| --- | ---: | ---: | ---: |
| twitterescaped | 513 | 724 | **+41.1%** |
| twitterescaped, unchecked | 547 | 805 | **+47.2%** |
| unicode escapes (synthetic) | 410 | 1019 | **+148.5%** |
| gsoc-2018 | 2413 | 2521 | +4.5% |
| llm_message | 1712 | 1735 | +1.3% |
| citm_catalog / twitter / canada / github_events | — | — | ±0.4% |

Corpus aggregate 1259 → 1324 MB/s (+5.1%). Only simple escapes are inline: with the `\u` decode
also inline, `Fast Escaped string` lost 18.5%, and moving `fusedUnicodeEscapeEnd` out of line made
that +2.6%. Escapes with diagnostics (bad hex, lone surrogate, past the chunk) fall back to the per
byte states, keeping error offsets and resumption identical; `JSONChunkBoundaryTests` pins them at
every split.

### Discovering whitespace instead of scanning for it

*Recorded 2026-08-16.*

Handling whitespace in each state's unrecognised-byte arm, so minified input pays no compare, was
built and measured 10–18% slower nearly everywhere:

| document | lookahead scan | discovered in dispatch |
| --- | ---: | ---: |
| citm_catalog | 1214 | 1015 (−17%) |
| twitter | 818 | 681 (−17%) |
| twitterescaped | 476 | 395 (−17%) |
| github_events | 962 | 848 (−12%) |
| gsoc-2018 | 2120 | 1898 (−10%) |
| canada | 676 | 660 (−2%) |
| llm_message | 1594 | 1633 (+2%) |
| unicode escapes | 393 | 269 (−32%) |

It replaced one compare in the loop with five (one per state) plus an enum return, and even
`canada`, with zero whitespace, lost 2%; the loop is register bound, not work bound. Kept from the
attempt: `JSONConformanceTests` pins whitespace in every legal position, rejection of non-whitespace
control bytes, and rejection of a whitespace-only document.

### Literals are already fast enough to be unmeasurable

*Recorded 2026-08-16.*

Replacing `consumeLiteral`'s byte loop with a masked word compare was built and reverted: literals
are at most 3.4% of any real document, and on the 62% literal `Fast Literals` payload it is a wash
bulk and −6% byte fed.

| variant | bulk | byte by byte |
| --- | ---: | ---: |
| **shipped: byte loop over the nested array** | **345** | **147** |
| masked word compare | 346 | 138 |

### Numbers: fused scan, two words

*Recorded 2026-08-11.*

Superseded by "Numbers, whole": the shipped parser is a greedy SIMD16 scan with a whole-token
parse. Under per digit emission, fusing scan and accumulation measured as below (ns per number):

| variant | small | medium | large | decimals |
| --- | --- | --- | --- | --- |
| span only, consumer re-scans | 4.68 | 9.43 | 16.73 | 6.87 |
| fused, checked overflow | 5.27 | 13.50 | 23.20 | 8.27 |
| **fused, wrapping + digit count** | **2.96** | **7.47** | **11.91** | **5.52** |
| fused, wrapping, packed word | 3.64 | 7.27 | 11.81 | 5.60 |

The win came from dropping per-digit overflow checks, not from fusion (+17% end to end on a number
dense payload). `NumberInfo` carries magnitude, decimal exponent, digit count and flags. Per digit
reporting was later reversed: a number is now reported once, whole, `.incomplete` is gone, and
`PartialSink.number` is a plain scalar apply.

### Keys: precomputed words, no Dictionary

*Recorded 2026-08-11.*

ns per lookup:

| strategy | 4 keys | 10 keys | 24 keys |
| --- | --- | --- | --- |
| static `[UInt64: Int32]` | 9.12 | 9.83 | 10.26 |
| switch on padded word | 2.32 | — | — |
| **hash + table** | **1.28** | **1.32** | **1.32** |

`Dictionary` is 7–8× slower (~30% of a token dense parse) and unsuitable for embedded. The leading
word is only a dispatch key: each case also checks decoded length and remaining padded words, which
fixed two aliasing bugs found by boundary tests.

### Storage: frames pointing into the value

*Recorded 2026-08-11.*

Frames hold pointers into the value being built; only the innermost open container is mutated, so
buffers cannot move under an open frame. `StreamDictionary` keeps values in an append-only,
insertion-ordered array for the same reason. A frame needs a stored property, which rules out
nesting into bridged Foundation structs such as `PersonNameComponents`.

### Schemas: a reference, not a value

*Recorded 2026-08-14.*

`StreamSchema` went from a ~136 byte struct of eight closures, copied on every frame access, to a
`final class`. p50:

| | value | reference |
| --- | --- | --- |
| Array of structs, bulk | 251 µs | **79 µs** |
| Array of structs, view read per 4 KB chunk | 255 µs | **79 µs** |
| Array of structs, byte fed | 514 µs | **350 µs** |
| Flat struct | 9.4 µs | **6.3 µs** |
| Twitter 631 KB | 27 ms | **23 ms** |
| retains, 100 users | 13,000 | **2,101** |

Malloc counts are identical, so the cost was retain traffic from copying. Holding the schema by
pointer would save the remaining ~2,100 retains (~10%) at the cost of macro changes and an
unchecked lifetime invariant, so it was not done. A shared refcount may contend under concurrent
parses; unmeasured.

### Views: paying for what you read

*Recorded 2026-08-12.*

`withView` hands over a borrowed `~Copyable` projection instead of copying via `current`; it does
not need `~Escapable`, and `SuppressedAssociatedTypes` is enabled on library targets only. Each
member goes through `_streamMemberView`, whose `View` defaults to `Self`.

| reading one member per byte, 7 KB array of structs | p50 |
| --- | --- |
| observe nothing | 449 µs |
| **through a view** | **459 µs** |
| through `current` | 24 ms |

### Optional payload access

*Recorded 2026-08-11.*

Embedded Swift rejects key paths, so frame entry helpers reinterpret a pointer to an `Optional` as
a pointer to its payload at offset zero. That is an implementation detail, confined to
`StreamFrameEntry.swift` and covered by the nested object and array tests.

### Macro generated code

*Recorded 2026-08-11.*

The macro sees only syntax, so constrained/unconstrained overload pairs route fields; element
schemas are built by `_streamSchema(for:)` where a concrete type is written, since overloads
resolve where a generic is written. Emitting every field into every apply switch is free at runtime
but doubles compile time (32.5 vs 16.3 ms/struct), so known type names go to one switch.

### Buffering

*Recorded 2026-08-11.*

Chunk size sweep, MB/s:

| chunk | document | token dense |
| --- | --- | --- |
| 1 B | 102 | 123 |
| 16 B | 1780 | 503 |
| 64 B | 3860 | 579 |
| 256 B | 5503 | 647 |
| 8 KB | 5695 | 685 |

The curve is call amortization. 256 B buffering reaches 97% of peak but is ~1.3 s of latency at
LLM rates, so buffering is not offered. A dedicated `parse(byte:)` is ~2× a one byte span.

---

## Results so far

*Recorded 2026-08-11.*

Fast interface, bulk, against the old parser on identical payloads:

| payload | old | new |
| --- | --- | --- |
| Long string 8 KB | 19.1 MB/s | **5219 MB/s** |
| Array of structs 7 KB | 2.0 | **467** |
| Nested arrays 4.5 KB | 0.35 | **250** |
| Dictionary 2 KB | — | **366** |

Byte by byte reaches 124–135 MB/s against 1–11 MB/s before. The convenience layer against the old
parser (the last measurements taken against it), and chunked snapshotting against its 3.6 ms bulk
floor:

| scenario | old | new | | old mallocs | new |
| --- | --- | --- | --- | --- | --- |
| whole payload, no observation | 3.6 ms | 161 µs | 22x | 4352 | 115 |
| byte fed, no observation | 15.0 ms | 423 µs | 36x | 18,000 | 115 |
| value after every byte | 15.0 ms | 20.0 ms | **0.8x** | 18,000 | 6398 |

| chunk | snapshots | snapshot per chunk | vs old | view read per chunk | vs old |
| --- | --- | --- | --- | --- | --- |
| 16 B | 394 | 1.4 ms | 2.5x | 204 µs | 17.5x |
| 64 B | 99 | 477 µs | 7.5x | 173 µs | 20.6x |
| 256 B | 25 | 238 µs | 15.0x | 164 µs | 21.8x |
| 1 KB | 7 | 183 µs | 19.5x | 161 µs | 21.9x |
| 4 KB | 2 | 167 µs | 21.4x | 161 µs | 22.2x |
| 1 B | 6293 | 20.0 ms | 0.2x | 439 µs | 8.1x |

Only per byte snapshotting loses to the old parser; the view path stays flat. These predate the
schema reference change (251 → 79 µs bulk). `twitter.json` fast interface: 649–675 MB/s bulk, 473
at 64 B chunks, 171–177 byte by byte.

---

## Phase status

*Recorded 2026-08-11.*

### Phase 0 — De-risk (done)

*Recorded 2026-08-11.*

Cross module specialization proven (client sink within ±4%; removing `@inlinable` costs ~8%),
`Span` verified at the 10.15 floor, and key paths confirmed rejected by Embedded Swift.

### Phase 0b — Embedded smoke (done)

*Recorded 2026-08-11.*

`SmokeTests/` builds and links the `EmbeddedSmoke` freestanding wasm executable, since embedded
failures are link time and invisible on Darwin.

### Phase 1 — Safe wins and test infrastructure (done)

*Recorded 2026-08-11.*

In-place string accumulation removed a quadratic term (8 KB 2558 → 1149 µs), the
`withContiguousStorageIfAvailable` fast path cut an 8 KB document from 16,000 mallocs to 53, and a
chunk boundary harness and in-repo benchmark package were added.

### Phase 2 — Core primitives (done)

*Recorded 2026-08-11.*

Added `StreamParseSink`, `NumberInfo`, `StreamSinkFailure`, the SIMD16 scanners, and the
`Stream*Convertible` conversion protocols, with bridging shims in `StreamParsing`.

### Phase 3 — The parser (done)

*Recorded 2026-08-11.*

`JSONParser` landed: `~Copyable`, typed throws, buffered keys with zeroed padding, strings emitted
as runs ending on UTF-8 boundaries, and escapes decoded into a reserved buffer tail. The ~100 case
adversarial corpus found trailing commas, unimplemented number grammar, overlong UTF-8, lone
surrogates and `--1` being accepted.

### Phase 4 — Macro and PartialSink (done)

*Recorded 2026-08-12.*

`StreamSchema`, `StreamFrame`, `PartialSink` with a discarding schema, `StreamDictionary`, frame
entry helpers, and macro emission of `streamMatchField` and the apply switches alongside the old
registration. A differential against the old parser found an empty string producing nil and inert
element schemas. `MockParser` porting moved to Phase 6.

### Phase 5 — Support types (done)

*Recorded 2026-08-12.*

Standard library, Foundation, CoreGraphics, swift-collections and `Tagged` conformances ported.
`Decimal` is built exactly from magnitude and exponent, `Data` is no longer quadratic, 128-bit
integers re-scan the token, and swift-collections types are bridging destinations only, with a
deprecation warning when a member declares one.

### Phase 6 — Conveniences and removal (done)

*Recorded 2026-08-14.*

`PartialsStream` and `AsyncPartialsSequence` landed, and the old parsers, YAML, JSON5 options and
the registration machinery were removed (68,000 lines deleted, 1,200 added). A `partials()` bug
where emitted states shared buffers written through raw pointers was fixed by a recursive
`streamSnapshot()`. Tests were ported, `withView` added, and `EmbeddedSmoke` now runs the real core.
The view layer needs `SuppressedAssociatedTypes` on the library targets only, keeping the 6.3.2
floor.

### Phase 7 — CI and hardening

*Recorded 2026-08-11.*

The embedded wasm job builds and runs `EmbeddedSmoke` (done). Open: a benchmark regression job
(the local baseline is 11 MB), re-measuring byte by byte on a quiet machine, nested arrays below
target, and one unreproduced SIGSEGV in the full suite.

### Phase 8 — StreamArray (done)

*Recorded 2026-08-14.*

`StreamArray` replaced `Array` as `Array.Partial` (source breaking), and `streamSnapshot()` was
removed since a plain copy is now the snapshot. Removing it exposed seven failures from
`StreamDictionary` writing through a shared buffer, fixed with a `pendingKey`/`pendingValue` open
entry that a repeated key resumes in its original slot. `Codable` and `CustomReflectable` added.

---

## Known gaps

*Recorded 2026-08-11.*

Open at the time: `Float` scaled parsing rounds twice; a container's initial slot is visible
before its value and survives a caught `.typeMismatch`; `null` follows `applyNull` (accepted only
where optional); error reasons are coarse and carry a byte offset rather than line and column;
`StreamDictionary` retention stays quadratic in key count because blocking cost 2x discarding;
depth is capped at 64; the optional payload and `Tagged` layout assumptions are test-mitigated;
`PersonNameComponents` streams quadratically; swift-collections containers cannot be parse targets;
nested arrays are below target; and concurrent schema refcount contention is unmeasured. Resolved
since: high surrogate checks, mismatched containers throwing, provisional numbers, and the Twitter
benchmark model.

---

## Freezing the completed prefix

*Recorded 2026-08-14.*

Per byte snapshot cost was quadratic in array length against the discarding floor:

| payload | discarding | snapshot per byte | retains |
| --- | --- | --- | --- |
| 10 users, ~600 B | 53 µs | 433 µs | 8.8K |
| 100 users, 6.3 KB | 516 µs | 24 ms | 658K |
| 400 users, 25 KB | 2.2 ms | 379 ms | 11M |

The cost is refcount traffic over copied elements, not allocation. Everything left of the cursor
is immutable, so a snapshot only needs its own copy of the open element, which `Array` cannot
express.

### The open element goes outside the storage

*Recorded 2026-08-14.*

The open element lives in an inline `pending` slot outside sealed storage, so a plain value copy
is a correct snapshot, the raw pointer bypass behind the `partials()` bug disappears, and commit
(once per element) is the only operation touching shared storage. Fixed size blocks bound that
commit to copying one block. No new sink event is needed: a container commits when the next element
opens.

### What the commit costs

*Recorded 2026-08-14.*

Every element is now copied out of `pending` when the next opens. Isolated append loop, p50:

| | array in place | pending, copied out | **pending, swapped out** |
| --- | --- | --- | --- |
| narrow, 100 | 8.0 µs | 10 µs | **7.6 µs** |
| narrow, 400 | 29 µs | 38 µs | **29 µs** |
| wide, 100 | 9 µs | 13 µs | **10 µs** |
| wide, 400 | 35 µs | 49 µs | **39 µs** |

Swapping a nil into the slot is one copy and taken as a move (`consume self.pending` does not
compile here); with it the tax is 0–11% within the append loop, 0–1% end to end. Blocks allocated
less than `Array`, and the estimated per element retain tax did not appear.

### What the snapshot saves

*Recorded 2026-08-14.*

400 elements, 25,200 snapshots:

| | array rebuild | pending copy | |
| --- | --- | --- | --- |
| dropped immediately | 84 ms, 25K mallocs, 5.08M retains | **86 µs**, 19 mallocs, 1.6K retains | 977x |
| 16 deep window | 85 ms | **1.91 ms**, 426 mallocs, 83K retains | 44x |

Keeping a 16-deep window roughly doubles the parse (1.91 ms against 1.49 ms), against 379 ms vs
2.2 ms before. Correctness was checked with `blockCapacity` 4, including snapshots taken mid string.

### Measured end to end

*Recorded 2026-08-14.*

Built and measured in one session, p50:

| | before | after | |
| --- | --- | --- | --- |
| Array of structs, bulk, discarding | 78 µs, 115 mallocs, 2201 retains | 81 µs, 112, 2103 | −4% |
| 100 users, byte fed, discarding | 360 µs, 115, 2101 | 351 µs, 112, 2003 | — |
| 400 users, byte fed, discarding | 1486 µs, 417, 9001 | 1465 µs, 423, 8612 | — |
| 100 users, snapshot per byte | 25 ms, 6398, 647K | **735 µs**, 112, 21K | 34x |
| 400 users, snapshot per byte | 394 ms, 26K, 11M | **3.06 ms**, 423, 87K | 129x |
| 8 KB document, snapshot per byte | 570 µs, 13, 17 | 560 µs, 13, 15 | — |

Snapshotting no longer allocates (6,398 → 112 mallocs, the parse's own count). The discarding bulk
row is 4% slower, the predicted commit copy. Snapshot per byte of 400 users is 2.1x the discarding
parse, against 269x before.

### Where the allocations went

*Recorded 2026-08-14.*

Allocations became conditional on the application keeping states. 100 users at varying retention:

| retention | old mallocs | new mallocs | old p50 | new p50 |
| --- | --- | --- | --- | --- |
| dropped immediately | 6398 | **112** | 25 ms | **0.74 ms** |
| window of 4 | 6589 | **399** | 24 ms | **0.85 ms** |
| window of 16 | 6589 | **399** | 24 ms | **0.85 ms** |
| window of 64 | 6589 | **399** | 24 ms | **0.85 ms** |
| every state | 6589 | **399** | 25 ms | **0.76 ms** |

Cost is per divergence point, so holding every state costs what holding 4 does (about three
mallocs per element). An element's own `String` storage is unchanged, still one allocation per
append when retained:

| | old | new |
| --- | --- | --- |
| mallocs | 7994 | 7994 |
| retains | 16K | 16K |
| p50 | 2.95 ms | 3.20 ms |

### The spine does not need to be unsafe

*Recorded 2026-08-14.*

An unsafe append-only spine was not built: a snapshot already retains one spine buffer (3.3
retains per snapshot in the 16-deep run), the spine's quadratic term only overtakes the
irreducible cost near n ≈ 200,000 elements, and an unsafe spine would race readers on reallocation.
A spine of spines is the noted answer if that size is ever reached.

### Sketch

*Recorded 2026-08-14.*

`StreamArray<Element>` holds sealed `blocks: [ContiguousArray<Element>]`, a filling `tail`, and an
inline `pending: Element?`, with a power-of-two `blockCapacity` of 32; it conforms to
`RandomAccessCollection`/`MutableCollection`, and `_openElement` commits the previous pending
element and returns the new slot's address.

### What this does to the three hazards

*Recorded 2026-08-14.*

Snapshots mutating each other and the parser writing below the frozen line are both gone, since
every write to sealed storage goes through the checked subscript. An element's own `String` storage
is unchanged. An append-only buffer with a visible count and a persistent bitmapped trie were both
ruled out (synchronisation, and per-append path copying respectively).

### The open path is inline all the way down

*Recorded 2026-08-14.*

The whole root-to-cursor path is now inline storage, so frame validity rests on layout rather
than mutation order. It requires the unenforced invariant that no write straddles a commit, which
removing per digit number reporting made safe.

### Costs and open questions

*Recorded 2026-08-14.*

API cost: array members of `Partial` and `Array.Partial` become `StreamArray<Element>`;
`Array`'s `StreamPartial` conformance and `streamSnapshot()` go. Open: `RangeReplaceableCollection`,
`@unchecked Sendable`, a sweep of block size B (32 assumed), early sealing, and the same treatment
for `StreamDictionary`. `CustomReflectable` is done. Chunk size remains the cheapest lever (64 B
chunks: 20 ms → 477 µs).

---

## Next: StreamDictionary

*Recorded 2026-08-14.*

Phase 8 gave `StreamDictionary` an open entry slot but left `storedKeys`, `storedValues` and its
`[String: Int]` index flat, so a kept state shares three buffers that the next committed entry
copies in full.

### The two easy fields

*Recorded 2026-08-14.*

Plan: make `storedKeys` and `storedValues` `StreamArray`s, leaving their own `pending` slots
unused since a repeated key must resume in place. A single `StreamArray<Entry>` was ruled out to
keep the key scan contiguous.

### The index: measured, and `Dictionary` loses outright

*Recorded 2026-08-14.*

The `[String: Int]` index copies and rehashes under retention. A byte keyed flat index beats it at
every size and on every axis. ns per lookup, diverse keys:

| strategy | hit 8 | hit 32 | hit 128 | hit 512 | miss 512 | build 512 |
| --- | --- | --- | --- | --- | --- | --- |
| materialising scan (today's) | 26.0 | 59.9 | 179.7 | 664 | 1328 | 670 |
| span scan | 15.6 | 27.3 | 85.9 | 320 | 621 | 322 |
| leading word scan | 10.5 | 11.7 | 34.5 | 111 | 199 | 121 |
| whole key hash scan | 15.6 | 16.9 | 47.9 | 143 | 254 | 125 |
| `[String: Int]` | 41.6 | 33.8 | 34.8 | 35.2 | 46.9 | 119 |
| **flat chained index prototype** | **15.6** | **13.0** | **12.4** | **14.2** | **10.1** | **39.1** |

Keys sharing their first eight bytes defeat the leading word prefilter but not a whole key hash:

| strategy | hit 8 | hit 32 | hit 128 | hit 512 |
| --- | --- | --- | --- | --- |
| span scan | 20.8 | 43.0 | 132.8 | 549 |
| leading word scan | 26.0 | 46.9 | 148.4 | 639 |
| whole key hash scan | 15.6 | 18.2 | 47.9 | 143 |
| `[String: Int]` | 41.6 | 37.8 | 37.5 | 37.1 |
| **flat chained index prototype** | **15.6** | **15.6** | **17.3** | **17.3** |

A scan matches `[String: Int]` at ~32–128 keys, but dropping the index would cost ~9% at 128 keys
and ~43% at 512. `StreamDictionary (String lookup)` now benchmarks the shipped table directly.
Parse level retention, `BenchmarkCounts` byte fed:

| keys | discarding | window 16 | snapshot per byte |
| --- | --- | --- | --- |
| 8 | 9.3 µs, 13 mallocs | 19.0 µs, 21 | 17.0 µs, 21 |
| 32 | 35.0 µs, 19 | 82.0 µs, 92 | 73.0 µs, 92 |
| 128 | 141 µs, 25 | 391 µs, 380 | 356 µs, 380 |
| 512 | 601 µs, 31 | 2.37 ms, 1532 | 2.30 ms, 1532 |

Three mallocs per key under retention, and a time ratio rising from 2.0x to 3.9x, is the quadratic
term; the discarding path is flat.

### The index: one table, one entry buffer

*Recorded 2026-08-14.*

A lookup hashes the span once (FNV-1a), probes an open-addressed `Int32` slot table and compares a
stored `UInt64` hash before bytes; key and hash share one entry buffer, because retention cost
tracks buffer count. Insertion order, embedded support and checked `Sendable` are preserved. A
fixed hash permits flooding, but a fully collided chain degrades to the whole key hash scan
(143 ns at 512 keys).

#### Shape

*Recorded 2026-08-14.*

`StreamDictionary` holds `entries: ContiguousArray<StreamDictionaryEntry>` (hash + key),
`storedValues`, an optional half-load `table`, the pending key/value/hash/slot, and an
`indexThreshold` of 8; `_openValue(forKey:initial:)` materialises a `String` only for a new key.

#### Built, and both structural guesses were wrong

*Recorded 2026-08-14.*

Blocking the storage and chaining the index were both built and lost:

| configuration | buffers | disc. 128 | disc. 512 | window 16 @128 | mallocs |
| --- | --- | --- | --- | --- | --- |
| `[String: Int]`, flat (before) | 3 | 141 µs | 601 µs | 391 µs | 380 |
| chained index, every field blocked | 5 | 287 | 1190 | 713 | 654 |
| chained index, every field flat | 5 | 135 | 558 | 427 | 637 |
| **one table, merged entry, flat** | **3** | **132** | **549** | **359** | **380** |

Blocking cost 2x on the discarding path because a dictionary reads its storage on every lookup,
and five buffers raised retention mallocs regardless of size. The shipped one-table form matches
the old malloc counts exactly and is 6–9% faster discarding at 128/512 keys and 8–19% faster under
retention. The retention quadratic is reduced, not removed; moving the table into the sink's frame
is the noted way out.

### On the hot path, not just under retention

*Recorded 2026-08-14.*

The probe compares hashes then bytes, so a repeated key never becomes a `String`, removing the old
per-occurrence allocation for keys past fifteen bytes. 36 byte keys at 128 entries:

| | ns | mallocs |
| --- | --- | --- |
| `[String: Int]` | 125.0 | one per lookup |
| materialising scan | 414.1 | one per lookup |
| **flat chained index prototype** | **40.4** | **none** |

### Plumbing the array pass established

*Recorded 2026-08-14.*

Planned for `StreamDictionary`: `RandomAccessCollection`, `CustomReflectable`, guarded `Codable`,
lazy `keys`/`values` projections instead of copies, and checked `Sendable`.

### Behaviour pinned first (done)

*Recorded 2026-08-14.*

`ContainerReentryTests` and `SnapshotStabilityTests` (28 cases) pinned behaviour before the storage
change. A repeated container key resumes the existing container; a repeated number replaces and a
repeated string concatenates (recorded, not endorsed). A container arriving at a scalar dictionary
value leaked its elements into it, pinned as a bug.

#### Fixed, and it was never dictionary specific (done)

*Recorded 2026-08-15.*

Six leaking sites were found, not one:

| destination | input | was | is |
| --- | --- | --- | --- |
| `StreamArray<Int>` element | `[[2,3]]` | `[3]` | `[0]` |
| `StreamArray<Int>` element | `[{"a":1}]` | `[1]` | `[0]` |
| `StreamArray<StreamArray<Int>>` | `[{"a":1}]` | `[[1]]` | `[[]]` |
| `[Int]` object field | `{"values":{"a":1}}` | `[1]` | `[]` |
| `StreamArray<Int>` root | `{"a":1}` | `[1]` | `[]` |
| `StreamDictionary<Int>` value | `{"a":[2,3]}` | `3` | `0` |

The root cause was `enterContainer(shape:)` ignoring the container kind; `Shape.canHold(container:)`
checked there fixes all six at no measurable cost. A discarded container still leaves its
materialised slot. Wrong contents in a right shape throw `.typeMismatch`, `null` is accepted where
the destination is optional, and a container at a scalar destination stays silent (an open
question). Snapshot stability holds at every shape tested.

### Duplicate keys: resume

*Recorded 2026-08-14.*

Decided: a repeated key resumes the stored value. Rejecting duplicates would refuse documents RFC
8259 permits; shadowing (last one wins) would make lookup free but is a semantic change to behaviour
the 28 cases pin, so it was left unspent.

### Order

*Recorded 2026-08-14.*

All seven steps are resolved: behaviour pinned, flat open-addressed index landed, blocking the
storage reverted (2x discarding), duplicate keys resume, the shape check fixed six sites, and
plumbing done, with a deeper embedded `_openValue` smoke blocked by missing Unicode normalization
symbols.

---

## Adversarial round: string shapes, whitespace, and two blind spots

*Recorded 2026-08-15.*

String shapes that defeat the run scanner, each ~8 KB, p50 MB/s:

| payload | bulk | 64 B chunks | byte by byte |
| --- | --- | --- | --- |
| Long string (control) | 9655 | — | — |
| Escaped string, every third byte `\n` or `\t` | 369 | 321 | 161 |
| Unicode escaped, everything `\uXXXX`, half surrogate pairs | 390 | 337 | 200 |
| Non-ASCII, mixed 2/3/4 byte sequences | 1347 | 1003 | 168 |
| Pretty printed users | 652 | 554 | 160 |
| Array of structs, compact (control) | 459 | — | 147 |

Escape density is a 26x cliff (~370 MB/s); full UTF-8 validation costs 7x against the ASCII
prefilter but is not a bottleneck; whitespace stays scalar (pretty printed 17 µs vs 14 µs compact).
A matched keys Twitter model measures identically, and the runners now trap on parse failure.

### Bugs found by the same pass

*Recorded 2026-08-15.*

Byte-fed invalid UTF-8 and escaped keys were untested, and both hid bugs, pinned in
`AdversarialConformanceTests`: keys starting with an escape were rejected; invalid UTF-8 straddling
a chunk boundary was accepted; almost-pairs of surrogate escapes were accepted; error offsets were
chunk relative; and a number longer than the buffer parsed in bulk but threw byte fed.

### Fixed, and what the fixes cost

*Recorded 2026-08-15.*

The three acceptance bugs are fixed: a stored `isKeyToken`, split validation in
`completePendingUTF8`, and a pending high surrogate check at every following event. Against
same-session pristine controls, p50 MB/s:

| | pristine control | fixed |
| --- | --- | --- |
| Twitter, byte by byte | 141 | 142 |
| Twitter, bulk | 730 | 730 |
| Non-ASCII string, byte by byte | 158 | 142 |
| Escaped string, bulk | 357 | 334 |
| Unicode escaped string, bulk | 378 | 377 |

Costs are ~10% on byte-fed non-ASCII and ~7% on escape dense strings; Twitter is unmoved. The long
number feed asymmetry remains open.

### The gap between the convenience layer and the sink

*Recorded 2026-08-15.*

Twitter, p50:

| | bulk | byte by byte |
| --- | --- | --- |
| fast interface, counting sink | 719 MB/s | 188 MB/s |
| convenience layer, discarding | 296 MB/s, 293 mallocs | 29 MB/s |
| gap | 2.4x | 6.5x |

The gap growing as chunks shrink points at per byte costs, chiefly `String.streamAppend` building
a `String` per chunk.

### Plumbing is not the gap

*Recorded 2026-08-15.*

Sink plumbing trims (in-place `pendingField`, thin cached targets, no probe allocation) were
built, measured and reverted. p50, retains:

| Stream, discarding | baseline | all trims | minus thin targets |
| --- | --- | --- | --- |
| Array of structs, bulk | 75 µs, 2103 | 75 µs, 2204 | 81 µs*, 2303 |
| Array of structs, byte fed | 325 µs, 2003 | 324 µs, 2104 | 338 µs*, 2203 |
| Flat struct | 5.2 µs, 45 | 5.2 µs, 48 | 5.3 µs, 47 |
| Long string, byte fed | 500 µs, 15 | 506 µs, 15 | 509 µs, 17 |

*Noisy run — p100 spiked to milliseconds — but the retain counts are exact.

Wall clock never moved and every trim added retains; ARC already elides those copies. The long
string row (~61 ns per byte of `String.streamAppend`) locates the gap in scalar conversion.

### The append itself, isolated

*Recorded 2026-08-15.*

Skipping UTF-8 re-validation was measured against `+= String(decoding:)` and a byte buffer floor,
p50:

| 8 KB ASCII accumulated | `+= String(decoding:)` | unsafe init | byte buffer |
| --- | --- | --- | --- |
| by 1 B | 194 µs | 242 µs | **35 µs** |
| by 64 B | 13 µs | 14 µs | **1.9 µs** |
| by 4096 B | 792 ns | 792 ns | 792 ns |
| fresh 14 B token, one append | 83 ns, 0 mallocs | 83 ns | — |
| fresh 23 B token, one append | 167 ns, 1 malloc | 208 ns | — |

Validation is not the cost; the fixed ~20 ns per call append machinery is. At 4 KB chunks nothing
remains to win; at small feeds only changing where bytes accumulate helps (sink batching ~15x, a
byte buffer type ~7x more), which led to `StreamString`.

---

## Numbers, whole: greedy scan, structured parse

*Recorded 2026-08-15.*

Per digit reporting is gone: a number is emitted once, complete, at its token's end. Part-boundary
emission was the intermediate design and died on exponents (`1.5e2` still jumps from 1.5 to 150).
With nothing to accumulate, finding the token and parsing it separate. Strategies measured on
512-token corpora, ns per number, p50:

| strategy | small 1–4d | medium 5–10d | large 17–19d | decimals | exponents |
| --- | --- | --- | --- | --- | --- |
| fused scalar (the old shape) | 19.5 | 41.0 | 91.8 | 31.2 | 27.3 |
| two-pass scalar | 15.1 | 27.3 | 56.6 | 18.1 | 23.4 |
| two-pass SWAR8 | 15.7 | 25.4 | 33.2 | 18.9 | 23.4 |
| greedy scalar | 13.4 | 25.4 | 54.7 | 17.7 | 19.5 |
| greedy SIMD16 | **12.6** | 23.4 | 50.8 | **16.9** | **19.5** |
| **greedy SIMD16+SWAR8** | 13.4 | **16.9** | **23.4** | 19.5 | 21.5 |

The fused per byte loop loses to everything once it no longer emits. The shipped combination is
the greedy SIMD16 class scan with 8-digit blocks in the digit runs, which pays 2.2x on 17–19 digit
ids. `NumberParseBenchmarks.swift`, which held the six variants as private re-implementations, has
since been deleted because it drifted from production; the number path is now measured by the
`Numbers` rows in `ParserShapeBenchmarks.swift`.

### Digit block width

*Recorded 2026-08-16.*

The digit-run-to-integer step measured across block widths, ns per digit run, p50, relative to
SWAR8:

| strategy | 4d | 1–4d | 8d | 5–8d | 9–15d | 16d | 17–19d |
| --- | --- | --- | --- | --- | --- | --- | --- |
| scalar | 0.88x | 0.88x | 1.36x | 0.96x | 1.68x | 2.04x | 2.49x |
| SWAR4 | **0.71x** | 0.98x | 1.00x | **0.85x** | 1.01x | 1.15x | 1.26x |
| SIMD4 | 0.76x | 0.98x | 1.14x | 0.90x | 1.10x | 1.27x | 1.23x |
| SWAR8 | 1.00x | 1.00x | 1.00x | 1.00x | 1.00x | 1.00x | 1.00x |
| **SIMD8** | 1.00x | 1.00x | **0.93x** | 0.97x | 1.03x | **0.88x** | **0.87x** |
| SIMD16 | 1.01x | 0.98x | 1.50x | 1.11x | 1.72x | 0.82x | 0.79x |
| SWAR8+SWAR4 | 0.78x | 1.02x | 1.00x | 0.84x | 0.99x | 0.95x | 1.02x |
| SIMD16+SIMD8+SIMD4 | 0.90x | 1.12x | 1.00x | 0.95x | 1.10x | 0.92x | 0.96x |

SIMD8 wins 7–13% wherever the block fires with no penalty elsewhere, so it replaced SWAR8 in
`streamParseEightDigits` (it needed the first reduction kept in `SIMD8<UInt8>` and the all-lanes
test as a 64-bit compare to avoid out-of-line calls). Narrower tiers and ladders do not pay. Digit
accumulation is ~2.2% of a `twitter.json` parse, so the change is below run-to-run variance. The
benchmark cannot be re-run because the scanners are `package`.

`consumeNumber` now does a greedy, stateless boundary scan over the number byte class, then one
structured walk (sign, integer, fraction, exponent) at the token end; a token reaching the chunk
end is buffered whole. The walk rejects `1e--2` and `1e+-2`, which the per byte rules accepted.
Malformed tokens like `1.2.3` are now one `.invalidNumber` at the token end, and an open number
contributes nothing to emitted state until it ends.

### Error offsets: absolute, and independent of chunking

*Recorded 2026-08-15.*

`error()` now adds `consumedByteCount` to the chunk-local offset, so every error names the absolute
byte it was detected at, identical at every split (invalid UTF-8 names the lead byte; `finish` no
longer double-counts). Sink-rejection offsets stay granularity-dependent by design.
`ErrorOffsetTests` pins both the split-independence and the exact detection byte per error kind.

### Measured end to end

*Recorded 2026-08-15.*

Whole emission against a pristine control, same session, p50:

| benchmark | control | whole emission | |
| --- | --- | --- | --- |
| Fast Nested arrays, bulk | 21 µs, 188 MB/s | **17 µs, 231 MB/s** | +23% |
| Fast Nested arrays, byte fed | 44 µs, 90 MB/s | **39 µs, 101 MB/s** | +12% |
| Fast Dictionary, bulk | 5043 ns, 391 MB/s | **4667 ns, 424 MB/s** | +8% |
| Fast Dictionary, byte fed | 18 µs, 106 MB/s | **16 µs, 123 MB/s** | +16% |
| Fast Twitter, bulk | 901 µs, 701 MB/s | **862 µs, 732 MB/s** | +4% |
| Fast Twitter, byte fed | 4.58 ms, 137 MB/s | **4.24 ms, 149 MB/s** | +9% |
| Fast Array of structs, bulk | 14 µs, 442 MB/s | 14 µs, 460 MB/s | +4% |
| Fast Long string, bulk (control payload) | 917 ns | 917 ns | — |
| Stream Array of structs, bulk | 75 µs | **69 µs** | +8% |
| Stream Array of structs, byte fed | 325 µs | 331 µs | noise |
| Stream Twitter, bulk | 2.18 ms | **1.99 ms** | +9% |
| Stream Twitter, byte fed | 22 ms | 22 ms | — |

Number-dense payloads gain; the string control does not move, and the offset accounting costs
nothing measurable. The cost: byte fed consumers see nothing while a number token is open.

---

## The benchmark suite: production only, and the shapes nobody measured

*Recorded 2026-08-16.*

The suite had 305 benchmarks, 182 of them sweeping seven key table strategies whose decision had
shipped. The rule now is that a benchmark measures shipped code; a strategy comparison earns a table
here and is then deleted (`StringAppendBenchmarks` is the exception, for an unapplied decision).
Prototype key tables, forked number strategies, the materialising dictionary sink and three
duplicate Stream rows were removed, plus one wrong "miss" row that was actually measuring an insert.

### What had no coverage at all

*Recorded 2026-08-16.*

Axes of shipped surface the suite never exercised:

| axis | why it was a hole |
| --- | --- |
| `bufferCapacity` | defaults to 4096, never swept; the supplied-buffer initializer appeared once, hardcoded |
| depth | capped at 64 by the container bitmask; nothing else in the suite nested past three |
| chunk boundaries | every chunked row fed powers of two, which land inside a token only by accident |
| schema width | key matching scans member words; no model declared more than six members |

### Buffer capacity, depth, schema width

*Recorded 2026-08-16.*

Buffer capacity is flat from 64 B to 64 KB (16–17 µs); it only decides whether a document parses.
Depth costs ~27 ns per object level, under half that per array level. Hitting the first or last of
48 members measures the same (83 µs): key matching is not linear in member count, because the
generated matcher switches on the leading word.

### Real datasets

*Recorded 2026-08-16.*

The rest of `yyjson_benchmark`'s corpus (`canada`, `citm_catalog`, `gsoc-2018`, `twitterescaped`,
`github_events`) and a generated escape-dense `llm_message.json` were added to `Resources/`. Bulk
MB/s p50 ranged from GSoC 1888 down to Canada 671 and Twitter escaped 438, the two floors being
per-byte work the SIMD scanner cannot skip. Rows at 1400 B, 16 KB and 64 KB chunks were added; the
convenience layer is flat across them. NDJSON is absent because the parser rejects trailing content.

### Tests, where speed is not the question

*Recorded 2026-08-16.*

Concurrency and malformed input became tests (`ConcurrentParsingTests`, `DepthLimitTests`,
`BufferCapacityTests`) rather than benchmarks. `BufferCapacityTests` pins that capacity bounds only
keys and numbers, not strings, which drain as chunks. The suite went from 305 to 201 benchmarks.

---

## Review round: state that outlived its token, an offset a fusion moved, and a schema per `[`

*Recorded 2026-08-17.*

A correctness read through `Fast/` with the cost of each fix measured. Four findings, all confirmed
against the built library and all fixed here.

### A sink rejection reported the wrong byte, and got one more token after it

*Recorded 2026-08-17.*

`fuseAfterValue` moved the cursor past the comma before `parse` read the sink failure, so the
reported offset named the next token and a failed sink got one more call:

| document | sink rejects | reported | should be |
|:---------|:-------------|---------:|----------:|
| `[1,2]`  | `number`     |        3 |         2 |
| `["a","b"]` | `stringEnd` |       6 |         4 |

The fusion now bails when the sink has already failed, so the offset no longer depends on whether
the following bytes were fusable; both cases are pinned at every split. Cost, against a rerun of
the same build:

| payload | before | after | run to run spread |
| :-------- | -------: | ------: | ------------------: |
| Canada | 848 MB/s | 842 | 0.2% |
| Nested arrays | 353 | 349 | 0.0% |
| Array of structs | 553 | 545 | 0.4% |
| GSoC 2018 | 2523 | 2493 | 1.0% |
| CITM catalog | 1476 | 1478 | — |

Under 1% and mostly inside the spread.

### A `StreamSchema` per `[`, and the benchmark that could not see it

*Recorded 2026-08-17.*

The macro built each container field's schema as an argument expression, so every `[` reaching the
field allocated two schema instances (~18 ns). No benchmark saw it because every model declared its
containers on the root; the new `Fields per element` row is that shape. The macro now hoists each
container field's schema to a `private static let` and passes it to `_streamEnterContainerField`:

| | before | after | |
| :--- | ---: | ---: | ---: |
| Fields per element — malloc | 2,017 | 816 | **-59.5%** |
| Fields per element — wall p50 | 631 µs | 509 µs | **-19.3%** |
| Fields per element — throughput | 33 MB/s | 41 MB/s | **+24%** |
| Schema 48 members — malloc | 17 | 16 | -1 (the one root array) |
| Twitter matched keys — malloc | 293 | 292 | -1 (ditto) |

`Optional.streamSchema` allocated a wrapped schema per token and now captures it once. Still open:
computed `streamSchema` on scalar roots, `StreamArray` and `StreamDictionary` builds per access,
since generic static stored properties are not allowed and a lock is worse.

### `paddedWord` had the padding and did not take it

*Recorded 2026-08-17.*

`paddedWord` was a byte loop; it is now one 8-byte load plus a 4/2/1 tail ladder, bounded by the
span because it is public. 6.35 → 0.98 ns per key (−84.6%). Document level, raw sink:

| payload | before | after |
| :-------- | -------: | ------: |
| CITM catalog | 1476 MB/s | 1498 |
| Twitter | 945 | 957 |
| GSoC 2018 | 2493 | 2511 |
| Array of structs | 545 | 551 |

+0.7% to +3.3%; the `Schema 48 members` rows are too short to resolve it.

### A note on reading these numbers

*Recorded 2026-08-17.*

`Real GSoC 2018` showed −3.8% in a combined run but was equal or faster when run alone against a
pristine control. As the largest payload it is the most sensitive to batch position, so a filtered
run is not comparable to a batch.

### Also found, not fixed

*Recorded 2026-08-17.*

Open items: `PartialSink.keyChunk` mishandled multi-chunk keys (later resolved by removing the key
trio); `JSONParser.init(buffer:)` has no minimum size check; `resolveScalarTarget` does not clear
`pendingDictionaryFrame`; a raw control byte in a string reports `.unterminatedString`; `finish()`
emits a buffered number before checking depth.

---

## StreamString: bytes accumulate, `String` is a read

*Recorded 2026-08-18.*

`String.Partial` is now `StreamString`: string fields accumulate raw UTF-8 in sealed 512-byte blocks
plus a tail (the `StreamArray` layout) and decode on read, instead of building a `String` per
escape-delimited chunk. Equality and hashing are byte-wise; the existing tests passed with no edits.
Measured on the `Layer` batch, p50:

| Layer, partial sink | before | after | mallocs |
| --- | --- | --- | --- |
| LLM message bulk | 382 MB/s, 2798 µs | **600 MB/s, 1782 µs** | 9088 → 6019 |
| LLM message 16KB chunks | 382 MB/s | **599 MB/s** | 9144 → 6022 |
| LLM message byte by byte | 30 MB/s, 35 ms | **62 MB/s, 17 ms** | 3735 → 6283 |
| Twitter bulk | 515 MB/s | 512 MB/s | 288 → 327 |
| CITM catalog bulk | 408 MB/s | 399 MB/s | 1932 → 2201 |

LLM message got +57% bulk and 2.05x byte fed. Isolated append, 8 KB accumulated then materialized:

| | by 1 B | by 64 B | by 4096 B | fresh 14 B | fresh 23 B |
| --- | --- | --- | --- | --- | --- |
| `String.streamAppend` | 199 µs | 13 µs | 833 ns | 83 ns, 0 mallocs | 208 ns |
| `StreamString` | **42 µs** | **4.6 µs** | 2.8 µs | 208 ns, 1 malloc | 208 ns |

Accepted costs: Twitter and CITM are flat but gained mallocs, because every non-empty `StreamString`
allocates a tail where short `String`s were inline; an inline small form is the follow-up.

### The `StringProtocol` question, and the bridge instead

*Recorded 2026-08-18.*

`StreamString` does not conform to `StringProtocol` (its index and element constraints would force
materialization). Instead it ships byte-wise `hasPrefix`/`hasSuffix`/`contains` and
`Substring.init(_:)` as an explicit bridge; equality goes through `streamBytesEqual`. Comparison
rows (`StringCompareBenchmarks`), p50 on equal operands:

| | `streamBytesEqual` | `elementsEqual` control | `String == String` |
| --- | --- | --- | --- |
| compare 23 B | 42 ns | 83 ns | — |
| compare 8 KB | **250 ns** | 10 µs | 625 ns, 1 malloc |
| compare 8 KB vs `String` | 333 ns | 10 µs | — |
| contains, match at end of 8 KB | 7.7 µs | 7.7 µs | — |
| hasSuffix 6 B of 8 KB | 83 ns | 83 ns | — |

Ordering uses `streamCompareBytes`, which compares the first unequal lane directly:

| ordering | equality probe + byte walk | `streamCompareBytes` |
| --- | --- | --- |
| 23 B, difference at end | 83 ns | 83 ns |
| 8 KB, equal | 333 ns | 292 ns |
| 8 KB, difference at byte 511 | 250 ns | **83 ns** |
| 8 KB, difference at value end | 500 ns | **292 ns** |

### The API round: scalars, forward characters, and one index currency

*Recorded 2026-08-18.*

Collection conformances live on views: `unicodeScalars` (bidirectional, `Int` byte-offset indices
shared with `utf8`) and `characters` (a forward `Sequence` delegating grapheme breaks to `String`).
Also added: `append`, `+=`/`+`, `TextOutputStream`, `TextOutputStreamable`, string interpolation,
byte-wise `Comparable`, and `range(of:from:)` returning `Range<Int>`. `count`, case mapping and
locale APIs were declined because members never materialize.

## Routing: frames borrow their schema, and two rewrites that measurement rejected

*Recorded 2026-08-18.*

With the counting sink as control, `partial sink, no values` rows were added for the widest gaps
(a `BenchmarkDiscardedScalar` control for dictionaries) to split routing from value writing. Bulk,
p50:

| Payload | counting | no values | matched | routing | values | routing share |
|---|---:|---:|---:|---:|---:|---:|
| Dictionary | 540 | 102 | 103 | 7.95 ns/B | −0.10 ns/B | **100%** |
| CITM catalog | 1451 | 437 | 405 | 1.60 ns/B | 0.18 ns/B | 90% |
| Twitter | 935 | 551 | 525 | 0.75 ns/B | 0.09 ns/B | 89% |
| Array of structs | 547 | 205 | 111 | 3.05 ns/B | 4.13 ns/B | 42% |
| LLM message | 1768 | 1505 | 608 | 0.10 ns/B | 0.98 ns/B | 9% |

Routing dominates everywhere except LLM message; on `Dictionary` it is all of the gap (`enterKey`
and opening the entry). Building the rows added a `precondition` on `sink.streamFailure` and found
that `_streamSchema(for:)` picks a schema by overload, not conformance.

### Durability before borrowing

*Recorded 2026-08-18.*

Borrowing schemas needs every schema to outlive the parse, which was false for hand-written
conformances with a computed `streamSchema`. `StreamParseableObject` now refines
`StreamContainerPartial`, and the parent hoists a child's schema into its own `private static let`,
closing the ownership graph.

### The witness rewrite, measured and rejected

*Recorded 2026-08-18.*

Replacing stored schema closures with a witness metatype measured 4.8 ns against 17.0 ns per call in
isolation, but made the parser slower: generic builders lost specialization (Dictionary 103 → 36
MB/s, CITM 405 → 269) and witnesses added retains. In `PartialSink` the closure load was already a
borrow, so the micro-benchmark's premise did not hold at the real call site.

### What did work: `BorrowedFrame`

*Recorded 2026-08-18.*

`PartialSink` lowers each `StreamFrame` to a trivial `BorrowedFrame` with an `unowned(unsafe)` schema,
so the frame stack stops retaining:

| Payload | before | after | retains |
|---|---:|---:|---|
| Dictionary — partial sink | 103 | **119** (+15.5%) | 313 → 311 |
| CITM catalog — partial sink | 405 | **429** (+5.9%) | 150,000 → **129,000** |
| Twitter — partial sink | 525 | 534 | 16,000 → **13,000** |
| LLM message — partial sink | 608 | 603 | 13,000 → 12,000 |
| Array of structs — partial sink | 111 | 111 | 1,913 → 1,811 |

Only `Dictionary` and `CITM catalog` clear the noise on wall clock; retain counts drop everywhere.
`ScalarTarget.schema` stayed strong because borrowing it cost LLM message 604 → 485 MB/s.

### The tripwire

*Recorded 2026-08-18.*

> **Superseded.** A `StreamFrame` no longer carries a schema: it names one of the entering schema's
> `children` by position, and the entering schema owns them, so the mistake this tripwire caught can
> no longer be written. `StreamSchemaBorrowAudit` and `SchemaBorrowAuditTests` are deleted. See "Frames
> name their schema by position".

`StreamSchemaBorrowAudit` held each borrowed schema weakly in debug builds and reported deallocation;
`SchemaBorrowAuditTests` proved it fired. Still open at the time: `Dictionary` at 119 against a 515
MB/s counting sink, and a byte-fed floor of 9–12 ns/B from one `stringChunk` per byte.

---

## The optional seam: one level of optionality, a field that is not zero, and a key that is whole

*Recorded 2026-08-19.*

An audit found three defects of one shape: an optional is stripped where the schema is built and
kept where the storage is declared. None had coverage; all were fixed.

### A scalar arriving at an object was absorbed by its first field

*Recorded 2026-08-19.*

Field `0` meant both "first member" and "this value itself", so `["abc"]` into
`StreamArray<Person.Partial>` silently wrote the first member. `StreamSchema.wholeValueField` (`-1`)
is now the sentinel, which also fixes `Optional`'s `applyNull` wiping a whole element. Measured
free, p50:

| Row (`Layer … bulk - partial sink`) | before | after |
| --- | ---: | ---: |
| Array of structs | 111 | 112 |
| Dictionary | 129 | 128 |
| Flat struct | 79 | 79 |
| Twitter | 553 | 556 |
| CITM catalog | 425 | 426 |

### A `Partial` stored two levels of optionality and understood one

*Recorded 2026-08-19.*

An optional property became an `Int??` member while its schema described `Int`, so scalars were
rejected and containers dropped their contents; only `null` worked. `partialTypeName` now describes
the wrapped type and `memberTypeName` adds one `?`. Macro codegen only.

### An optional dictionary member did not compile

*Recorded 2026-08-19.*

`streamPartialValue` called `mapValues` on an optional `[String: Int]?`; it maps through it now.


### A key has no chunked form

*Recorded 2026-08-19.*

`keyBegin`/`keyChunk`/`keyEnd` were removed from `StreamParseSink`, leaving `key(_:)`: a key is
always delivered whole and contiguous, which the matcher path requires. The change moved
`Layer LLM message bulk - counting sink` by ~−5–6% and the partial row by ~+3.6%, attributed to code
layout rather than cost; `Flat struct` rows are too noisy to read.

### Optional elements: open the slot, copy the closures

*Recorded 2026-08-19.*

`[String?]`, `[String: String?]` and `[Person?]` segfaulted because storage and schema disagreed.
Using `Optional`'s wrapper cost 2.4x (73.5 vs 32.1 ns/element). Instead the optional builders open
the slot as `.some(...)` and `_streamOptionalElementSchema` copies the wrapped closures verbatim,
adding only `applyNull`: 32.9 ns/element, no change on the layer rows. `[{}]` into `[Person?]` now
reads as one empty `Person`. `{"scores":null}` on a container field also works now.

### `streamElementSchema`: the type answers, not the spelling

*Recorded 2026-08-19.*

(Since renamed along with the schema cache's `StreamSchema.Usage`: `streamElementSchema` and
`streamElementInitialValue()` are `streamArrayElementSchema` and `streamInitialArrayElement()`,
dictionaries read the new `streamDictionaryValueSchema`/`streamInitialDictionaryValue()` pair, which
defaults to them, and `streamContainerSchema`/`_streamContainerPrepare` are
`streamObjectMemberSchema`/`_streamObjectMemberPrepare`. The names below are as they were.)

The macro only recognised sugared spellings, so `Array<Int?>`, aliases and roots stayed at 77 ns
against 32. Two defaulted `StreamPartial` requirements, `streamElementSchema` and
`streamElementInitialValue()`, overridden only by `Optional`, let the type decide. 20,000 element
array, ns/element:

| | before | after |
| --- | ---: | ---: |
| `var xs: [Int]` | 31.9 | 32.4 |
| `var xs: [Int?]` | 32.4 | 31.9 |
| `var xs: Array<Int?>` | **77.0** | **32.6** |
| root `StreamArray<Int>` | 31.6 | 31.5 |
| root `StreamArray<Int?>` | **73.5** | **32.8** |

No cost elsewhere.

### An entry exists from the moment its key does

*Recorded 2026-08-19.*

A dictionary entry for an optional value now reads `Optional(0)` between its key and value, matching
the non-optional rule that an entry exists from the moment its key does. Publishing entries only once
their value arrives was not taken.

---

## Structural dispatch: the state machine was living in memory

*Recorded 2026-08-20.*

`consumeStructuralRun` was 28% of `canada` and 32% of `citm_catalog`, for runs of two to four bytes.
The run loop stored and reloaded `state`, `depth` and `containers` through `self` on every byte.

### Register-resident state

*Recorded 2026-08-20.*

`consumeStructuralRun` now keeps `state`, `depth` and `containers` in locals written back by `defer`,
with `topIsObject` computed lazily in the arms (eagerly it measured 2–9% slower). Interleaved, p50:

| benchmark | control | register state | |
| --- | ---: | ---: | ---: |
| Fast Nested arrays, bulk | 11.7 µs | 10.2 µs | **-13.3%** |
| Real Canada, bulk | 2701 µs | 2576 µs | **-4.6%** |
| Real GSoC 2018, bulk | 1061 µs | 1028 µs | -3.1% |
| Real LLM message, bulk | 563 µs | 549 µs | -2.5% |
| Real CITM catalog, bulk | 1067 µs | 1042 µs | -2.3% |
| Real GitHub events, bulk | 48.7 µs | 47.7 µs | -2.0% |
| Fast Pretty printed users, byte by byte | 61.1 µs | 59.8 µs | -2.1% |
| Real Twitter, bulk | 596 µs | 590 µs | -0.9% |

### Classifying the window ahead of time, measured and rejected

*Recorded 2026-08-20.*

Classifying a sixteen byte window once and visiting content bytes by bitmask, and separately peeling
two bytes scalar, were measured against register state:

| benchmark | register state | window classified | peel 2 bytes scalar |
| --- | ---: | ---: | ---: |
| Real CITM catalog, bulk | 1061 µs | 1138 µs (+7.3%) | 1083 µs (-0.0%) |
| Real Canada, bulk | 2628 µs | 2795 µs (+6.4%) | 2672 µs (-0.4%) |
| Real Twitter, bulk | 602 µs | 619 µs (+2.9%) | 598 µs (-1.0%) |
| Real GitHub events, bulk | 49.1 µs | 48.6 µs (-0.9%) | 47.7 µs (-1.3%) |
| Real GSoC 2018 / LLM message, bulk | — | ±0.5% | ±1.5% |
| Fast Pretty printed users, byte by byte | 60.4 µs | 63.8 µs (+5.6%) | 58.8 µs (-3.7%) |

rejected: structural runs are two to four bytes, so the classify chain sits on the critical path at
every entry; the scalar peel is noise. Neither is in the tree.

### Fusing the colon after a key: measured across seven variants, and rejected

*Recorded 2026-08-20.*

Fusing `":` and the value's first byte into the key's closing quote gave bulk gains (`Fast
Dictionary` −16 to −20%, GitHub −7 to −12%), but every one of seven variants had a disqualifying
cost:

| variant | shape | disqualifying cost |
| --- | --- | --- |
| recurse | run tail-calls itself for the fused token | the self-call is a real `bl`, not TCO'd — unbounded stack, one frame per token in a chunk; ~34K frames / 5 MB on a single-chunk GSoC, survives the 8 MB main thread and overflows a worker |
| loop, `let isKey` local | switch on the fusion, flip a local, `continue` | local spilled into the content loop; byte fed `Long string` +32%, `LLM message` +31% |
| loop, `isKeyToken` field | as above, flag read from the field | no escaped-string cliff, but the loop back-edge keeps the content loop's live ranges up: byte fed `Long string` +15%, `LLM message` +15%, `Pretty printed` +8% |
| return to dispatcher (three forms: enum, `let isKey`, field flag) | fuse, return the cursor, let `parse` re-enter — the exact shape of the accepted comma fusion | `Fast Escaped string` bulk **+62%**, in every form |
| out of line fusion helpers | the two fusions `@inline(never)` | escaped cliff gone, but the per-boundary call outweighs the structural-run it skips: `Twitter` +6%, `CITM`/`Canada`/`GSoC`/`GitHub` +3-4% |

`consumeStringRun` is at its register ceiling, so a second inlined fusion costs `Fast Escaped string`
62% even when it never runs. Rejected.

---

## Keys in place: the padding nobody read, and the function that could not hold the branch

*Recorded 2026-08-20.*

A key paid a copy into the parser buffer, a validate call and a sixteen byte zero store, to support
chunk-cut keys and the `keyPaddingByteCount` guarantee. No reader ever used the padding, so the
guarantee is retired: a key span is a borrow readable within its count.

### Where the in-place read lives is the whole result

*Recorded 2026-08-20.*

Emitting in-place keys from `consumeStringRun` cost −9 to −12%. Instead `consumeStructuralRun` reads
a key whose closing quote is in the chunk and continues through the colon to the value; cut or
escaped keys go through the new `consumeKeyRun`, and `consumeStringRun` is values only. Interleaved,
three rounds, p50:

| benchmark | before | keys in place | |
| --- | ---: | ---: | ---: |
| Real Twitter escaped, bulk | 683 µs | 539 µs | **−21.1%** |
| Real CITM catalog, bulk | 1053 µs | 902 µs | **−14.3%** |
| Real GitHub events, bulk | 48.0 µs | 42.0 µs | **−12.5%** |
| Real Twitter, bulk | 603 µs | 530 µs | **−12.1%** |
| Real GSoC 2018, bulk | 1027 µs | 933 µs | **−9.1%** |
| Fast Dictionary, bulk | 3.1 µs | 2.4 µs | −24.0% |
| Real Canada / Fast Nested arrays / Escaped / Unicode escaped / Non-ASCII, bulk | — | — | 0 to +0.2% at p0 |
| Fast Long string, byte by byte | 45.9 µs | 46.0 µs | +0.1% |
| Real LLM message, byte by byte | 6238 µs | 6394 µs | +2.5% |
| Real Twitter escaped, byte by byte | 3269 µs | 3365 µs | +2.9% |
| Fast Pretty printed users, byte by byte | 59.1 µs | 60.7 µs | +2.8% |
| Fast Escaped string, byte by byte | 35.7 µs | 37.3 µs | +4.7% |

Byte fed escape rows pay 2–5%. A key in one chunk is no longer bounded by buffer capacity, and
`StreamParsingLayout` is gone.

### Three cheap fixes from the disassembly, one kept

*Recorded 2026-08-20.*

Kept: `NumberInfo.Flags` statics as `@inlinable public static var` instead of addressor calls
(`canada` −8.1%). rejected: replacing the number scanner's `umov` ladder with a `uminv` reduction
(`citm_catalog` +10.5%, as short numbers pay the reduction's dependent latency). rejected: splitting
`validateUTF8IfNeeded` into an inline guard (noise, and more stack traffic in `consumeStringRun`).

---

## UTF-8 validation in vectors: the three table lookups, and the one instruction Swift cannot say

*Recorded 2026-08-20.*

The scalar validator ran at ~1.35 GB/s and walked long `llm_message` runs end to end for a single
non-ASCII byte, which was most of its strict-versus-unchecked gap.

### The algorithm

*Recorded 2026-08-20.*

Keiser and Lemire's lookup validator: three sixteen-entry nibble tables ANDed per lane, plus a
continuation mask and an end check, sixteen bytes a block. `tbl` is reached through a header-only C
target, `StreamParsingShims` (`vqtbl1q_u8`); the previous-byte views are overlapping unaligned loads,
with a zero-padded scratch for short runs and tails.

### Where the kernel lives, and the two shapes that lost

*Recorded 2026-08-20.*

Shifting views in with `ext` from Swift ran 2.6x slower (half-vectorized lanes), so the arm64 block
kernel is one C function, `stream_parsing_utf8_block_errors`; the Swift path is the portable
reference. In C, overlapping loads still beat `ext` (−10.5% on `Fast Non-ASCII string`).
`UTF8ValidationTests` checks both against the stdlib decoder; the scalar walk only runs to locate an
error.

### Measured

*Recorded 2026-08-20.*

Interleaved, three rounds, p50:

| benchmark | before | vector validator | |
| --- | ---: | ---: | ---: |
| Real LLM message, bulk | 569 µs (1880 MB/s) | 308 µs (3480 MB/s) | **−46.0%** |
| Real Twitter, bulk | 518 µs (1219 MB/s) | 454 µs (1390 MB/s) | **−12.3%** |
| Real Twitter, 16 KB chunks | 518 µs | 460 µs | −11.3% |
| Fast Non-ASCII string, bulk | 6.3 µs (1.3 GB/s) | 1.4 µs (5.8 GB/s) | **−77.6%** |
| Fast Non-ASCII string, 64 B chunks | 8.3 µs | 4.0 µs | −51.5% |
| Fast Non-ASCII string, byte by byte | 45.9 µs | 43.3 µs | −5.6% |
| CITM / GSoC / Twitter escaped / Escaped / Unicode escaped, bulk | — | — | −1 to +0.3% |
| Real LLM message, byte by byte | 6525 µs | 6619 µs | +1.4% |

ASCII documents do not move; `llm_message` strict is within ~10% of unchecked.

## Unchecked mode: three flags, and only one of them was ever paying

*Recorded 2026-08-21.*

Each `JSONParserConfiguration` flag was measured alone against strict, `Payload MB/s`:

| payload | strict | noUTF8 | noNumbers | noLiterals | unchecked |
| --- | ---: | ---: | ---: | ---: | ---: |
| LLM message | 3520 | **+44.0%** | +0.2% | +0.0% | **+44.1%** |
| Twitter | 1433 | +3.5% | +0.6% | +0.6% | +4.4% |
| CITM catalog | 1971 | +1.0% | +0.7% | +0.3% | +1.2% |
| GSoC 2018 | 3681 | +0.0% | +0.1% | +0.2% | −0.2% |
| GitHub events | 1608 | −0.9% | −0.2% | −0.3% | +0.0% |
| Canada | 962 | −1.4% | −1.4% | −1.5% | +0.3% |
| Twitter escaped | 1086 | **−7.3%** | −0.1% | +0.0% | **−5.6%** |

Only `validatesUTF8` paid, and turning validation off made `twitterescaped` slower (the unchecked
scanner was `@inline(never)`). So all three flags, `JSONParserConfiguration` and
`streamStringRunEnd` were deleted; a lone high surrogate is now always an error.

### Measured

*Recorded 2026-08-21.*

| granularity | representative rows | delta |
| --- | --- | --- |
| bulk | LLM 3570→3750, GSoC 3756→3844, Non-ASCII 6885→7711 | −2.2% … **+12.0%** |
| 16 KB | LLM 3552→3744, GSoC 3718→3806, Twitter 1433→1452 | **+1.3% … +5.4%** |
| 64 B | Long string 6433→6657, Non-ASCII 2117→2140 | −3.5% … +3.5% |
| 13 B | Escaped 526→567, non-ASCII 453→466 | −1.9% … **+7.8%** |
| 7 B | Escaped 421→447, structs 375→388 | −0.7% … **+6.2%** |
| 3 B | Unicode escaped 312→330, structs 259→267 | **−6.1%** … +5.8% |
| 1 B | Escaped 209→166, Unicode escaped 282→175, LLM 165→140 | **−13% … −38%** |

`llm_message` gains 6%. The 1 B regression is the `parse` inlining cliff: removing the field flipped
an optimiser decision so `parse` calls out to the token consumers once per byte; forcing them inline
was worse and reverted. `Fast Unicode escaped string` is negative at every granularity, unexplained.

---

## The dead-code pass: what nothing was calling

*Recorded 2026-08-21.*

Every declaration in `Sources` with no caller was deleted (309 lines): `Internal/UTF8State.swift`,
`Internal/String+Capitalized.swift`, the rejected lane-shift shims and their tests, twenty-one ASCII
constants and five `UInt8` predicates, and four unused public members.

### Two protocol requirements

*Recorded 2026-08-21.*

`StreamStringConvertible.streamReserve(utf8ByteCount:)` was never called through the protocol and was
removed. `StreamParseSink.string(_:)` was removed too: whole-string emission was never built, and it
comes back with a benchmark if it is.

---

## Cheap first tiers: one of three landed, and the census said which

*Recorded 2026-08-22.*

`streamStringRun`, `streamNumberRunEnd` and `streamWhitespaceEnd` receive the chunk end, so the only
hybrid shape is a cheap general-register first pass in front of the vector body. A census of spans
as the scanner sees them sized each tier:

| document | kind | spans | <8 | <40 | >=40 |
|---|---|---:|---:|---:|---:|
| twitter | string | 19,327 | 28% | 92% | 8% |
| twitterescaped | string | 51,145 | 74% | 98% | 2% |
| citm | string | 26,606 | 47% | 100% | 0% |
| gsoc | string | 49,141 | 37% | 71% | 29% |
| llm_message | string | 17,503 | 29% | 68% | 32% |
| canada | number | 111,126 | **0%** | 100% | 0% |
| mesh | number | 73,013 | 58% | 100% | 0% |
| citm | number | 14,392 | 6% | 100% | 0% |
| twitter | number | 4,900 | 90% | 100% | 0% |
| citm | ws | 76,337 | 34% | 100% | 0% |
| twitter | ws | 28,826 | 57% | 100% | 0% |
| gsoc | ws | 41,713 | 52% | 100% | 0% |
| mesh / canada | ws | 73,042 | 100% | 100% | 0% |

Each tier was built by patching a pristine copy so the control is byte-identical to HEAD.

### Landed: two bytes of bitmap test in front of the whitespace vector body

*Recorded 2026-08-22.*

A two-byte straight-line bitmap test in the out-of-line `streamWhitespaceRunEnd`, p50 against a
byte-identical control:

| document | payload | HEAD | now | |
|---|---:|---:|---:|---:|
| gsoc-2018 bulk | 3250K | 3,711 | **4,207** | +13.4% |
| github_events bulk | 64K | 1,609 | **1,790** | +11.2% |
| twitter bulk | 617K | 1,396 | **1,497** | +7.2% |
| twitter 16KB chunks | 617K | 1,393 | **1,497** | +7.5% |
| citm_catalog bulk | 1687K | 1,952 | **2,087** | +6.9% |
| citm_catalog 16KB chunks | 1687K | 1,945 | **2,077** | +6.8% |
| mesh bulk | 707K | 700 | **742** | +6.0% |
| mesh 16KB chunks | 707K | 700 | **737** | +5.3% |
| twitterescaped bulk | 549K | 1,090 | 1,086 | -0.4% |
| llm_message bulk | 1045K | 3,615 | 3,617 | +0.1% |
| canada bulk | 2198K | 946 | 945 | -0.1% |

No row regresses more than 1%. It resolves only one-byte runs, so the gain tracks their share:

| document | ws runs | len 1 | len 2 | >= 3 | median | gain |
|---|---:|---:|---:|---:|---:|---:|
| mesh | 73,024 | 100% | 0% | 0% | 1 | +6.0% |
| twitter | 28,826 | 46% | 0% | 54% | 7 | +7.2% |
| github_events | 2,526 | 45% | 0% | 55% | 5 | +11.2% |
| gsoc-2018 | 41,713 | 45% | 0% | 55% | 5 | +13.4% |
| citm_catalog | 76,337 | 34% | 0% | 66% | 21 | +6.9% |

Runs of two do not occur and wider peels lost on `citm_catalog`, so the bound is two. Two tests were
added, since the vector body previously had no direct coverage.

### Rejected: a SWAR first word in front of the string scanner

*Recorded 2026-08-22.*

Median −0.4%: `Fast Escaped string` +38.5%, but `Fast Long string - 64B chunks` −35.5%. It helps
runs of eight bytes or fewer and makes nine-to-sixteen byte runs pay a word and a block.

### Rejected: a bitmap peel in front of the number scanner

*Recorded 2026-08-22.*

Median −1.0%: `canada` −11.7%, `mesh` −10.3%. A peel bounded at four never sees the terminator of
`mesh`'s median four-byte number. A `vshrn_n_u16` movemask leaf shim is the better lever.


## Porting `streamStringRun` to C: the kernel got better and the parse got slower

*Recorded 2026-08-22.*

The string scanner was rewritten as a C kernel in `StreamParsingShims`, measured, rejected and
reverted (2026-08-22). Nothing from it is in the tree.

### Why it looked promising

*Recorded 2026-08-22.*

A `static inline` C function is bodiless in SIL, and `vshrn_n_u16` (the arm64 movemask) is reachable
only from C. The movemask kernel shortened the hit path's dependency chain. Standalone C harness,
8 KB of fixed-length ASCII runs, MB/s:

| run length | SIMD16 movemask | SIMD16 `uminv` | SIMD16 2x | SWAR |
|-----------:|----------------:|---------------:|----------:|-----:|
| 1          | 272             | 273            | 251       | 366  |
| 2          | 408             | 409            | 376       | 548  |
| 4          | 663             | 682            | 623       | 904  |
| 8          | 1192            | 1203           | 1128      | 1431 |
| 16         | 2120            | 1954           | 1993      | 2454 |
| 24         | 3178            | 2886           | 2855      | 3230 |
| 32         | 3799            | 3903           | 3519      | 4064 |
| 64         | 6368            | 6291           | 5847      | 5387 |
| 256        | 14701           | 14300          | 14841     | 8066 |
| 4096       | 23133           | 23133          | 23481     | 9198 |

Movemask beats `uminv` by 8–10% at 16–32 byte runs.

### What it cost, and the experiment that found out why

*Recorded 2026-08-22.*

Real documents were flat, but chunked and byte-fed string rows regressed (`Fast Non-ASCII string -
64B chunks` −37.8%); median −0.5%. Not the forced inlining into `consumeStructuralRun`: re-declining
it fixed the size, not the regressions. A C transliteration of the Swift algorithm regressed the
same, so the cost is the Swift/C boundary; no return representation was free.

### What this says about porting kernels to C generally

*Recorded 2026-08-22.*

A C kernel cannot take part in Swift's per-call-site inlining decisions. Use C for capability Swift
lacks, not for better codegen of something Swift can already express.

### The two questions this was built to answer

*Recorded 2026-08-22.*

The 2x string unroll compiles cleanly in C and still loses (median −1.5%), so the approach, not the
Swift traps, was the problem. SIMD does not always beat SWAR in C: the crossover is ~40 bytes, from
SIMD's per-call entry cost (SWAR +39.3% on `Fast Escaped string`, −51.8% on `Fast Long string`,
median −2.3%), so SWAR is not a replacement.
## The short integer kernel: eight bytes, backwards

*Recorded 2026-08-21.*

`emitNumber`'s digit loop is eleven instructions per digit, so a flat-cost kernel crosses over at
two digits. Digits are the wrong axis, though: segments (dot, exponent) dominate digits roughly
three to one, as the synthetic rows show.

| row | shape | ns/number |
| --- | --- | --- |
| `Numbers small integers` | 2.9 digits, no dot, no exponent | 9.0 |
| `Numbers large integers` | 19 digits, no dot, no exponent | 11.5 |
| `Numbers floats` | 3-6 digits, **dot + exponent** | 14.5 |

### The kernel

*Recorded 2026-08-21.*

`streamShortInteger` parses an unsigned integer of one to eight digits with no loop and no
data-dependent branch, by reading the eight bytes *ending* at the token and right-aligning them so
no scaling step is needed. Eighteen hot-path instructions against the rejected branchless tail's
thirty-five; `Numbers small integers` gains 7.4%. The mask must precede the `0x30` bias, or a
preceding byte below `'0'` borrows into the leading digit; `ShortIntegerKernelTests` pins it.

### SWAR against SIMD, and where each one belongs

*Recorded 2026-08-21.*

SWAR, a hybrid and a pure SIMD form were measured over three interleaved rounds (`Payload MB/s`
p0); SWAR won. The pure SIMD form scalarised a runtime-mask `replacing(with:where:)`, and the clean
hybrid still lost on GPR/NEON crossings. Rule: SIMD wins where data is already in vectors and stays
there; SWAR wins where the answer is needed in a GPR and the token is short.

| row | eligible | control | **SWAR** | hybrid | pure SIMD |
| --- | --- | --- | --- | --- | --- |
| `Numbers small integers - bulk` | 100% | 444 | **477 (+7.4%)** | 461 (+3.8%) | 359 (-19.1%) |
| `Real Mesh - bulk` | 57.7% | 682 | **712 (+4.4%)** | 699 (+2.5%) | 644 (-5.4%) |
| `Real Twitter - bulk discarding` | -- | 631 | **647 (+2.5%)** | 636 (+0.8%) | 645 (+2.1%) |
| `Real Canada - bulk` (control) | 0.1% | 951 | 950 | 950 | 950 |
| `Numbers floats - bulk` | 0% | 721 | 699 (-3.1%) | 696 (-3.5%) | 681 (-5.5%) |

| form | GPR/NEON crossings in `emitNumber` | crossings in the kernel | instructions |
| --- | --- | --- | --- |
| **SWAR** | 5 | **0** | **255** |
| hybrid | 9 | 4 | 269 |
| pure SIMD | 23 | 14 | 306 |

### What it costs where it does not apply

*Recorded 2026-08-21.*

`Numbers floats` loses 3.1% (short decimal tokens enter the kernel and fail on the `.`) and
`Numbers large integers` loses 2.9% from code layout. No real payload regresses; the exponent shape
appears in 0 of 468,000 real corpus numbers. Hoisting the shape test into
`streamNumberRunEndShimmed` was rejected on cost before being built: the masked horizontal OR adds
~12 instructions to the scanner's critical path.

### Coverage, and what is left

*Recorded 2026-08-21.*

Every real-corpus token falls into one of four shapes; the kernel takes shape A. D is half the
corpus by token count only because canada is 55% of all numbers.

| shape | corpus | who it serves | status |
| --- | --- | --- | --- |
| A, unsigned integer <= 8 digits | 20.4% | llm 100%, github 91%, twitter 78%, mesh 51% | **built** |
| B, unsigned integer 9-16 digits | 8.7% | **citm 93.7%**, twitter 12.6% | open, cheap (one more `ldr`) |
| C, signed or decimal <= 16 digits | 21.1% | **mesh 44.4%**, canada 9.4% | open, needs `tbl` |
| D, decimal 17-19 digits | 49.8% | **canada 90.6%** | open, needs `tbl2` |
| exponent, or > 19 digits | **0.0%** | nothing real | general walk |

### B, the nine to sixteen digit integer: built, measured, REJECTED

*Recorded 2026-08-22.*

`streamMediumInteger` (two words, `high * 100_000_000 + low`) was correct and rejected: CITM +1.4%,
but Mesh discarding -2.8% and `Numbers floats` -3.9%, because long decimal tokens now paid two
loads and masks before declining. The selection metric was wrong: benefit scales with eligible
tokens per byte, not eligibility. `streamEightDigitWord` and `streamWordHasNonDigit` were kept, and
a `package` kernel must enforce its own range. The first control silently parsed every >8-digit
number as 0 via Swift's smart shift; run the test suite against the control too.

| row | B eligible | A only | A+B | |
| --- | --- | --- | --- | --- |
| `Real CITM catalog - bulk` | **93.7%** | 1970 | 1997 | **+1.4%** |
| `Real Twitter escaped - bulk discarding` | -- | 452 | 459 | +1.5% |
| `Real Twitter - bulk discarding` | -- | 635 | 642 | +1.1% |
| `Real Mesh - bulk` | 4.9% | 700 | 700 | 0.0% |
| `Real LLM message - bulk discarding` | -- | 721 | 712 | -1.2% |
| `Real GSoC 2018 - bulk discarding` | -- | 611 | 601 | -1.6% |
| `Real Mesh - bulk discarding` | -- | 145 | 141 | **-2.8%** |
| `Numbers floats - bulk` | 0% | 688 | 661 | **-3.9%** |

| | numbers/KB | B eligible | B eligible per KB |
| --- | --- | --- | --- |
| citm | 8.3 | 93.7% | **7.8** |
| mesh | 100.9 | 4.9% | 4.9 |
| twitter | 3.3 | 12.6% | 0.4 |

### C, the decimal kernel: built, measured, REJECTED -- and the size ceiling this exposes

*Recorded 2026-08-22.*

A decimal kernel that splits at the dot (`integer * 10^fractionDigits + fraction`, no shuffle) was
correct across 900,000 randomised cases and rejected: Mesh -14.2%, CITM -2.4%, the two payloads it
was for. `Numbers large integers` loses 5.1% without entering it, which identifies code size as the
cause: `emitNumber` grows from 255 to 570 instructions.

| row | shape | A | A+C | C only |
| --- | --- | --- | --- | --- |
| **`Real Mesh - bulk`** | 51% A / 44% C | 725 | **622 (-14.2%)** | **570 (-21.4%)** |
| `Numbers floats` | **0% eligible** | 714 | 488 (-31.7%) | 497 (-30.4%) |
| `Numbers small integers` | 100% A | 487 | 468 (-3.9%) | 348 (-28.5%) |
| `Real CITM catalog - bulk` | **94% C** | 2014 | 1966 (-2.4%) | 1983 (-1.5%) |
| `Numbers large integers` | 0% eligible | 1736 | 1647 (-5.1%) | 1647 (-5.1%) |
| `Real GSoC 2018 - bulk` | 0, control | 3867 | 3859 (-0.2%) | 3853 (-0.4%) |

### The variable that predicted all three kernels

*Recorded 2026-08-22.*

Neither coverage nor coverage times density predicted the outcomes; size added to `emitNumber` did.
That sets a ceiling of roughly one kernel (A); further number work has to come out of the existing
path, such as outlining the `.invalidNumber` construction and demoting the exponent walk.

| kernel | size added to `emitNumber` | eligible/KB on its best payload | outcome |
| --- | --- | --- | --- |
| **A**, unsigned integer <= 8 digits | +40 | 51 (mesh) | **+7.4%, +4.4%, landed** |
| B, unsigned integer 9-16 digits | +65 | 7.8 (citm) | -3.9% worst, rejected |
| C, decimal <= 16 digits | +315 | 42.6 (mesh) | **-14.2%, rejected** |

### `NumberInfo.digitCount`: measured and retained

*Recorded 2026-08-23.*

Deleting `digitCount` measured as noise: the optimizer already drops unread fields in specialized
sinks, and the 16-byte stride does not change. Since `NumberInfo` is public and external sinks may
read it, the field stays.

| row | with `digitCount` | without | change |
| --- | ---: | ---: | ---: |
| `Numbers floats - bulk` | 698 | 699 | +0.1% |
| `Numbers large integers - bulk` | 1702 | 1699 | -0.2% |
| `Numbers small integers - bulk` | 477 | 479, then 477 | 0 to +0.4% |
| `Real Canada - bulk discarding` | 437 | 429, then 432 | -1.1 to -1.8% |
| `Real Mesh - bulk discarding` | 361 | 364, then 363 | +0.6 to +0.8% |

### A backward read is invisible to assertions about values

*Recorded 2026-08-22.*

Kernel C shipped an out-of-bounds backward read that no test caught: unit tests padded the prefix,
and parser tests read into mapped memory. `NumberBufferBoundsTests` (numbers at offsets 0-24, bare
documents, byte-fed vs bulk) is kept; it only fails under `swift test --sanitize=address`, which CI
does not currently run.

---

## Native fixed-width arrays: `InlineArray`

*Recorded 2026-08-23.*

`InlineArray<count, Element>` now streams when `Element` does, gated to Apple OS 26. Slots start at
`Element.streamInitialValue()`, the frame's `pendingField` is the cursor, and `appendElement` gained
an `Int32` index rather than a second witness. The table measures 512 width-four arrays
(`Payload MB/s` p0, allocations per parse): +12% to +56%, with mallocs cut to ~30.

| element shape | dynamic | inline | change | malloc dynamic -> inline |
| --- | ---: | ---: | ---: | ---: |
| strings | 35 | 40 | +14% | 544 -> 32 |
| booleans | 36 | 52 | +44% | 544 -> 32 |
| numbers | 48 | 69 | +44% | 544 -> 32 |
| objects | 61 | 95 | +56% | 542 -> 30 |
| mixed object, bulk | 83 | 95 | +14% | 2,075 -> 27 |
| mixed object, 64-byte chunks | 74 | 83 | +12% | 2,075 -> 27 |

The real-world sweep shows no directional regression from the ordinary-array route check.

| structured bulk row | before | after |
| --- | ---: | ---: |
| Canada, SIMD coordinates | 434 | 437 |
| Mesh, SIMD influences | 364 | 361 |
| Canada, nested dynamic control | 134 | 137 |
| Mesh, nested dynamic control | 257 | 263 |
| CITM catalog | 448 | 444 |
| GSoC 2018 | 603 | 602 |
| GitHub events | 415 | 412 |
| LLM message | 709 | 715 |
| Twitter | 637 | 640 |
| Twitter escaped | 447 | 454 |

## Fixed-capacity strings: `StreamInlineString`

*Recorded 2026-08-25.*

> **Removed.** `StreamInlineString` is gone; its advantage came mostly from costs `StreamString`
> later shed. See "`StreamString` holds one reference". This section is history.

`StreamInlineString<capacity>` was an `Int32` count plus `InlineArray<capacity, UInt8>`: no
allocator, append is a compare and a memcpy, copy is O(capacity). It was an additive sibling
available only where `InlineArray` is, for fields the schema bounds.

### Overflow is a parse failure, and the appliers stopped returning `Bool`

*Recorded 2026-08-25.*

Overflow rejects rather than truncates: `streamAppend` and `applyString` now return
`StreamApplyResult` (`applied`, `unsupported`, `capacityExceeded`), measured free. Fixed arrays
with too many elements now report `capacityExceeded`.

### The chunk check that cost 8.7%, and the fold that did not

*Recorded 2026-08-25.*

Branching on the applier's result per `stringChunk` cost 8.7% on Twitter discarding (the branch
broke a tail call; outlining it was worse). Folding the result with `max`, `applied` lowest, and
reading it once at `stringEnd` cost +1.1%; the fold is sticky so a later fitting chunk cannot mask
a refusal. A byte-fed improvement on the discarding rows reproduced (+41% escaped Twitter) but is
not explained.

| row | HEAD | branch per chunk | `max` fold |
| --- | ---: | ---: | ---: |
| Real Twitter - bulk discarding | 2268 µs | 2465 (+8.7%) | 2294 (+1.1%) |
| Real LLM message - bulk discarding | 1758 µs | 1786 | 1751 |
| Real Twitter escaped - byte by byte | 10.0 ms | 7.3 ms | 7.15 ms |

| row | HEAD | now |
| --- | ---: | ---: |
| Real Twitter escaped - byte by byte discarding | 46 | 65 (+41%) |
| Real LLM message - byte by byte discarding | 22 | 25 (+13.6%) |
| Real LLM message string capacity hint - byte by byte discarding | 23 | 25 (+9%) |
| Real Twitter escaped - byte by byte | 72 | 72 |
| Real LLM message - byte by byte | 63 | 63 |

### The full real-world sweep, and why most of it says nothing

*Recorded 2026-08-25.*

A single pass over 62 `Real .*` rows swung -10% to +92%; re-measuring the largest movers with three
settled runs collapsed nearly all of it. Sweep to find candidates, then settle them with repeated
runs.

| row (Payload MB/s) | HEAD | now | change |
| --- | ---: | ---: | ---: |
| Real Twitter - bulk discarding | 349 | 349 | none |
| Real Mesh - bulk discarding | 185 | 184 | -0.3% |
| Real Twitter escaped - bulk discarding | 248 | 244 | -1.4% |
| Real LLM message string capacity hint - bulk discarding | 544 | 533 | -2.0% |

### The route the sink cannot name

*Recorded 2026-08-25.*

One leaf route, `valueInlineString`, plus the capacity carried in the schema's `fixedElementCount`
lets `PartialSink` append to any `StreamInlineString<N>` through a raw pointer, recognized at
`stringBegin` for fields, array elements and dictionary values. `_streamStringSchema` reads the
capacity from a static requirement on `StreamStringConvertible`, so the OS-26 gate stays in the
type's own file; the layout is checked against `MemoryLayout` at schema build. Optionals stay on
the generic path.

### Measured: it wins in a field and loses in a container, and the reason is the route

*Recorded 2026-08-25.*

On 2,048 records of three short string fields, the inline string wins as a bounded field (-9.6%
bulk, -37% snapshot per byte, -62% retains) and loses badly as a container element. The loss is the
missing closed container route (`arrayStreamString` has one), plus a per-element capacity cost;
until container routes exist the type is for bounded fields, or containers where allocation count
matters more than throughput.


| row | `StreamString` | `StreamInlineString` | change |
| --- | ---: | ---: | ---: |
| Fields, bulk | 2322 µs | 2099 µs | **-9.6%** |
| Fields, byte by byte | 4020 µs | 3582 µs | **-11%** |
| Fields, snapshot per byte | 19 ms | 12 ms | **-37%** |
| Fields, retains (snapshot per byte) | 671 K | 256 K | **-62%** |

| row | `StreamString` | inline 32 | inline 64 | inline 128 | inline 512 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Array short, bulk | 371 µs | 870 | 985 | 1201 | 2324 |
| Array short, byte by byte | 766 µs | 1257 | | | |
| Array short, snapshot per byte | 3381 µs | 3074 | 3228 | 3564 | 4899 |
| Dictionary short, bulk | 416 µs | 1350 | | | |
| Array medium, bulk mallocs | 2127 | 80 | | | |

### What the fold costs the string path, and the `|=` variant that did not help

*Recorded 2026-08-25.*

On synthetic string rows the `max` fold costs up to 10.8% (escaped bulk), tracking chunks per byte;
long single-chunk strings are flat. A `|=` over disjoint bits instead of `max` measured the same
and was reverted: the cost is the per-chunk load-store on the sink's storage, not the `cmov`.
Letting unbounded destinations skip the fold via the schema is untried and would need macro work
for object schemas.

| row | HEAD | `max` fold |
| --- | ---: | ---: |
| Fast Escaped string - bulk | 286 | 255 (-10.8%) |
| Fast Escaped string - 64B chunks | 264 | 241 (-8.7%) |
| Fast Long string - byte by byte | 75 | 70 (-6.7%) |
| Fast Escaped string - byte by byte | 116 | 110 (-5.2%) |
| Fast Long string - 64B chunks | 3196 | 3039 (~-5%) |
| Fast Long string - bulk | 8001 | 7946 | 
| Leaf Array String, Leaf Dictionary String, Non-ASCII bulk, Layer partial sink | | flat |

### The container gap is the route, not the storage

*Recorded 2026-08-25.*

Removing `StreamString`'s closed container route puts it where the inline string already is: parity
in an array, ~10% behind in a dictionary (zero-init). The container loss is entirely the missing
route; the capacity sweep is a separate effect. A route through the schema's `appendElement`
witness looked worth building.

| row | `StreamString` with route | `StreamString` without route | inline 32 (never had one) |
| --- | ---: | ---: | ---: |
| Array short, bulk | 371 µs | 887, 886, 887 | 881, 883, 913 |
| Dictionary short, bulk | 416 µs | 1238, 1240, 1380 | 1364, 1354, 1470 |

### The container route cannot be reached through indirection: built, measured, REJECTED

*Recorded 2026-08-25.*

Two witness-based dictionary routes were built and rejected: within noise of the generic path.
Sending concrete `StreamString` through the same witness costs 418 -> 1100 µs, so the concrete
route's advantage is that `_openValue` inlines into the sink, which no witness can recover. The
remaining options are a raw stride-parameterized container open or using the type only for bounded
fields. The route and `openValueStorage` were reverted; `inlineCapacity` was kept.

| dictionary, 2,048 short values | wall clock |
| --- | ---: |
| `StreamString`, concrete route (`openKnownDictionaryValue`) | 418 µs |
| `StreamString`, through a raw-returning witness | 1100, 1099, 1248 |
| `StreamInlineString<32>`, generic path | 1350, 1354, 1470 |
| `StreamInlineString<32>`, through `enterKey`, frame discarded | 1398, 1507, 1614 |
| `StreamInlineString<32>`, through a raw-returning witness | 1347, 1443, 1507 |

## The power-of-ten table: what a Swift array global actually cost

*Recorded 2026-08-27.*

`digitPow10Value`'s two `[Double]` globals cost a `__DATA` load behind an array header, emitted
once-init functions (paid in debug and Embedded), a sign branch with two bounds checks, and an
out-of-line call returning `Optional<Double>`. `Pow10_Double.c` replaced them with one `.rodata`
run of 633 `double`s reached through an `always_inline` accessor, checked bit-for-bit by
`Pow10TableTests`; the lookup becomes two instructions.

### Measured: a small win exactly where the census says it should be

*Recorded 2026-08-27.*

The exact path runs only when the significand fits 2^53 and the exponent is non-zero; the census
shows how often that is. Twelve interleaved rounds measured ~0.7% p0 wins on the rows that use it
and 0.00% on rows that cannot; mainly a correctness-and-size cleanup (664 lines to 32).

| payload | exponent == 0 (no lookup) | pow10 exact path | Eisel-Lemire / fallback |
| --- | ---: | ---: | ---: |
| `mesh.json` | 55.6% | **44.4%** | 0.0% |
| `canada.json` | 0.0% | **8.8%** | 91.2% |
| `citm_catalog.json` | 100.0% | 0.0% | 0.0% |

| row | p0 | p50 |
| --- | ---: | ---: |
| `Numbers floats - discarding` (nearly every token) | **-0.77%** | -1.80% |
| `Real Mesh - bulk discarding` (44%) | **-0.72%** | -0.80% |
| `Real Canada - bulk discarding` (8.8%) | +0.32% | -0.14% |
| `Real Canada - 16KB chunks discarding` | +0.39% | +1.93% |
| `Numbers large integers - discarding` (never reaches it) | 0.00% | -0.87% |
| `Numbers floats - bulk` (fast sink, no conversion) | 0.00% | -0.15% |

### Follow-up: only 0 ... 22 are exact scales

*Recorded 2026-08-27.*

Rounded powers from `10^23` up can double-round (`1639941743779501e23` landed one ULP low), so the
exact-path table is now `10^0 ... 10^22` (184 bytes); larger exponents go to Eisel-Lemire or the
standard parser. x86-64: Canada discarding 1.4-1.8% faster p0, Mesh flat, the synthetic exact-float
row 1.3% slower (unexplained).

### Follow-up: the Eisel-Lemire table covers all of `Double`

*Recorded 2026-08-27.*

Eisel-Lemire's table now has all 651 rows, `10^-342 ... 10^308` (10,416 bytes), generated by
`Scripts/generate_pow10_128.py`. Wide-exponent `[Double]` conversion is 17.5x faster and its
allocations fall from 6,102 to 232; a normal-exponent guard on the subnormal rounding recovered
about half of Canada's initial 2% regression, and the out-of-line form was worse.

| row | 45 rows | 651 rows | change |
| --- | ---: | ---: | ---: |
| wide exponents, `[Double]` | 7,414,643 ns | **422,997 ns** | **17.5x faster** |
| wide exponents, raw sink | 198,746 ns | **197,695 ns** | -0.5% |
| ordinary floats, `[Double]` | 120,338 ns | **119,705 ns** | -0.5% |
| Canada, `[Double]` | 225 MB/s | 222 MB/s | -1.3% |
| Mesh, `[Double]` | 3,906,340 ns | 3,910,223 ns | +0.1% |

## Where `canada.json`'s number budget actually goes

*Recorded 2026-08-27.*

A standalone probe of the transcribed kernels, adding one stage at a time, split canada's 33.6 ns
per number (x86-64). There is no dominant stage; the largest is token decomposition (fraction and
exponent), not the scan or the conversion.

| stage | ns/number | delta | share of 33.6 |
| --- | --- | --- | --- |
| number-run scan, SIMD16 | 8 | 8 | 24% |
| \+ integer digit accumulation | 12 | 4 | 12% |
| \+ sign, dot, fraction, exponent | 23 | **11** | **33%** |
| \+ Eisel-Lemire | 30 | 7 | 21% |
| full parse (parser state machine, sink, containers) | 33.6 | 3.6 | 11% |

### Three hypotheses, all measured, all rejected

*Recorded 2026-08-27.*

Eisel-Lemire is 7 ns (21%), not dominant; the earlier 18 ns figure used the wrong baseline.
Returning a bare `Double` with an `inout Bool` was slower than `Double?`. A SWAR conversion of the
scalar digit tail measured 29 ns against 23, because counting the tail walks the digits twice.

### Two facts that bound what is worth trying

*Recorded 2026-08-27.*

91.2% of canada's numbers exceed 2^53 and reach Eisel-Lemire, a property of full-precision GeoJSON.
The second 64x64 multiply fires on 0.76% of tokens and Eisel-Lemire declines on 0.145%; neither is
worth optimizing.

### The pow10 table is not a cache problem

*Recorded 2026-08-27.*

canada's exponents span -15 to 0, so the working set is 16 rows in four L1-resident cache lines.

## Cache line behaviour in the x86 scanners: measured, and it is not the constraint

*Recorded 2026-08-27.*

Three alignment and load-port theories were measured against. Four overlapping unaligned loads in
the AVX2 UTF-8 kernel beat the simdjson `permute2x128`/`alignr` shape by 17-19%; aligning the string
scan to 32 bytes is 4-56% worse because short runs end in the prologue; and canada's number scan is
not bandwidth-bound (2577 MB/s standalone vs 594 full parse). The scan was never a large share of
the work.

| document | four overlapping loads | one load + `permute2x128`/`alignr` |
| --- | --- | --- |
| `llm_message` | **13926** | 11497 (-17%) |
| `twitter` | **14350** | 11692 (-19%) |
| `canada` | **15101** | 12479 (-17%) |

| document | unaligned `loadu` | align-to-32 first |
| --- | --- | --- |
| `llm_message` | **2397** | 1962 (-18%) |
| `twitter` | **1899** | 830 (**-56%**) |
| `canada` | **2577** | 2480 (-4%) |

## Inter-block ILP in the AVX2 scanners

*Recorded 2026-08-28.*

The AVX2 UTF-8 validator's main loop now validates two 32-byte blocks and pays one `vptest` per 64
bytes; the gain is mainly the removed reduction and loop control (+0.4 to +1.1%, function 635 to
871 bytes). A late two-block string-scan unroll was measured and rejected: +14.1% on the long
synthetic row but GSoC -2.0% and LLM -0.8%, so the one-block loop (228 bytes) remains.

| row | 32 byte loop | 64 byte loop | change |
| --- | ---: | ---: | ---: |
| Fast Non-ASCII string, bulk | 5243 MB/s | **5299 MB/s** | **+1.1%** |
| Fast Non-ASCII string, 64 B chunks | **850 MB/s** | 848 MB/s | -0.2% |
| Real LLM message, bulk | 2241 MB/s | **2251 MB/s** | **+0.4%** |
| Real LLM message, 16 KB chunks | 2211 MB/s | **2223 MB/s** | **+0.5%** |
| Real Twitter, bulk | 734 MB/s | **735 MB/s** | +0.1% |
| Real Twitter, 16 KB chunks | 724 MB/s | **727 MB/s** | +0.4% |

| row | one block | late two-block | change |
| --- | ---: | ---: | ---: |
| Fast Non-ASCII string, bulk | 7415 MB/s | **8463 MB/s** | **+14.1%** |
| Fast Non-ASCII string, 64 B chunks | **893 MB/s** | 878 MB/s | **-1.7%** |
| Real GSoC 2018, bulk | **2091 MB/s** | 2049 MB/s | **-2.0%** |
| Real GitHub events, bulk | 880 MB/s | **895 MB/s** | +1.7% |
| Real LLM message, bulk | **2255 MB/s** | 2237 MB/s | **-0.8%** |
| Real Twitter, bulk | 736 MB/s | **746 MB/s** | +1.4% |

## Inter-block ILP on arm64: reduction removal pays, latency removal does not

*Recorded 2026-08-28.*

The arm64 counterpart of the AVX2 work is not symmetric: of four candidates built and measured, two
landed and two were rejected. Removing a per-block cross-lane reduction (`uminv`/`umaxv` plus
`fmov`) is the lever; manual interleaving is not, and neither is latency that sits beside a loop
rather than inside it.

### Landed: defer the UTF-8 validator's per-block reduction

*Recorded 2026-08-28.*

`streamValidateUTF8Shimmed` now ORs each block's error vector into an accumulator and reduces once
per run (one `fmov` in the whole function), since the validator answers only valid or invalid.
Non-ASCII bulk +5.7%, LLM +3.0%, no regressions. A 2x unroll on top was measured and rejected: the
target rows were identical while canada, gsoc and citm lost 2-3% to code growth.

| row | before | after | change |
| --- | ---: | ---: | ---: |
| Fast Non-ASCII string, bulk | 7013 MB/s | **7415 MB/s** | **+5.7%** |
| Real LLM message, bulk | 3571 MB/s | **3677 MB/s** | **+3.0%** |
| Fast Non-ASCII string, 64 B chunks | 2071 MB/s | **2117 MB/s** | **+2.2%** |

### Landed: the arm64 movemask, and the lane the mask already held

*Recorded 2026-08-28.*

`streamNumberRunEndShimmed`'s per-lane `umov`/`cbz` ladder (about sixty inlined instructions) was
replaced by `stream_parsing_movemask_u8`, a C leaf wrapping `vshrn_n_u16`, with the bound check
fused into the lane computation. Mesh +5.6%, Canada +3.1%, no real payload regressing; the one loser
is `Payloads.matrix` (-7.9%, one-to-three digit integers), where the ladder's parallel `umov`s exit
sooner and no movemask formulation can win. The earlier `uminv` rejection was dependent latency to
the lane, not vector work. A plain movemask and a loop-test-only movemask were both rejected; the
gain is deleting the exit.

| row | ladder | movemask | change |
| --- | ---: | ---: | ---: |
| Numbers floats, bulk | 666 MB/s | **783 MB/s** | **+17.6%** |
| Real Mesh, bulk | 714 MB/s | **754 MB/s** | **+5.6%** |
| Numbers wide exponent floats, bulk | 1629 MB/s | **1708 MB/s** | **+4.8%** |
| Numbers large integers, bulk | 1622 MB/s | **1684 MB/s** | **+3.8%** |
| Real Canada, bulk | 907 MB/s | **936 MB/s** | **+3.1%** |
| Real GitHub events, bulk | 1737 MB/s | **1757 MB/s** | +1.2% |
| Real LLM message, bulk | 3545 MB/s | **3580 MB/s** | +1.0% |
| Real CITM catalog, bulk | 2010 MB/s | **2028 MB/s** | +0.8% |
| Real GSoC 2018, bulk | **4061 MB/s** | 4054 MB/s | -0.2% |
| Real Twitter, bulk | **1454 MB/s** | 1450 MB/s | -0.2% |
| `Payloads.matrix` (both spellings) | **453 MB/s** | 418 MB/s | **-7.9%** |

### Rejected: the whitespace run end, in two forms

*Recorded 2026-08-28.*

Reading `streamWhitespaceRunEnd`'s mask as two `UInt64`s and taking the lane from `rbit`/`clz`
measured mixed twice (CITM/Twitter up, GSoC/Pretty down), and the exit-only variant was worse,
falsifying the hypothesis behind it. Not kept.

| variant | CITM bulk | Twitter bulk | GSoC | Pretty printed |
| --- | ---: | ---: | ---: | ---: |
| body and exit | **+1.2%** | **+1.7%** | -1.3% | -0.5% |
| exit only, body byte-identical | +0.6% | +0.4% | -0.9% | -0.5% |

### Rejected: the string run hit path, where the chain was real and the cost was not

*Recorded 2026-08-28.*

`consumeStringRun`'s hit path had a nine-deep chain and a stack spill once per span. Both a
lane-only movemask and a full word-domain rewrite (spill gone, frame `0xb0` to `0x90`) measured
nothing: medians +0.14% and +0.07%, CITM -0.9%. Removing a serial chain pays where the chain is the
loop, not where it sits beside it; prefer per-iteration targets. It also shows the C port's -37.8%
on `Fast Non-ASCII string, 64 B chunks` was the boundary, not the algorithm.

### Two methodology notes

*Recorded 2026-08-28.*

Discard any row whose `Payload MB/s` and wall-clock metrics disagree by more than about 1.5 points.
The machine drifts at the 1% level across sweeps; eight-round two-way sweeps are steadier, and
1%-magnitude rows in a single sweep should not be given signs.

---

## The byte the whitespace scan already loaded

*Recorded 2026-08-28.*

`streamWhitespaceEndByte` returns `(end, byte)` so `consumeStructuralRun` dispatches from a
register instead of reloading the byte `streamWhitespaceEnd` just compared. The register allocator
also stopped spilling `depth` on the back edge (stack accesses 89 -> 83); the two effects cannot be
separated. Two eight-round sweeps: every row +0.2 to +3.4%, byte-fed flat, no regressions.

| document | before | after | sweep 1 | sweep 2 |
| --- | ---: | ---: | ---: | ---: |
| CITM catalog, bulk | 1305 MB/s | 1344 MB/s | +2.68% | +2.99% |
| GSoC 2018, bulk | 2525 | 2611 | +2.69% | +3.41% |
| GitHub events, bulk | 1075 | 1106 | +2.60% | +2.88% |
| Canada, bulk | 550 | 561 | +2.00% | +2.00% |
| **Twitter, bulk** | **912** | **929** | **+1.86%** | **+1.86%** |
| Twitter, 16 KB chunks | 903 | 917 | +1.66% | +1.55% |
| Twitter escaped, bulk | 598 | 607 | +1.51% | +1.51% |
| LLM message, bulk | 2429 | 2457 | +0.82% | +1.15% |
| Mesh, bulk | 435 | 437 | +0.46% | +0.23% |
| LLM message / Twitter escaped, byte by byte | — | — | flat | flat |

### The same defect at the fusion site: built, measured, REJECTED

*Recorded 2026-08-28.*

The same substitution in `fuseAfterValue` removed the duplicate load as intended and was rejected:
Twitter -6.67%, CITM -6.40%, byte-fed -6 to -8%, with only number- and long-string-heavy documents
gaining. It extends the byte's live range backward across the whitespace branch in
`consumeStringRun` and `consumeNumber`, which are at their register ceiling. Only the structural
run change is in the tree.

| document | structural run only | + fusion site |
| --- | ---: | ---: |
| Twitter, bulk | 930 MB/s | 868 (**-6.67%**) |
| CITM catalog, bulk | 1343 | 1257 (-6.40%) |
| GitHub events, bulk | 1109 | 1058 (-4.60%) |
| Twitter, 16 KB chunks | 918 | 874 (-4.79%) |
| GSoC 2018, bulk | 2601 | 2547 (-2.08%) |
| Twitter escaped, bulk | 607 | 598 (-1.48%) |
| LLM message, bulk | 2455 | 2571 (+4.73%) |
| Mesh, bulk | 437 | 454 (+3.89%) |
| Canada, bulk | 561 | 569 (+1.43%) |
| LLM message, byte by byte | 81 | 76 (**-6.17%**) |
| Twitter escaped, byte by byte | 91 | 84 (**-7.69%**) |

---

## Two dispatchers, one transformation, opposite signs

*Recorded 2026-08-29.*

Feeding the switch from a register and replacing the jump table with a ladder was applied to both
`parse` (per token) and `consumeStructural` (per structural byte), with opposite results. What is
being dispatched on decides it, not the transformation.

### Landed: the structural step's state ladder

*Recorded 2026-08-29.*

`consumeStructural`'s `switch state` became a ladder over `rawValue`, reaching each arm in one to
three compares; `consumeStructuralRun` went 2128 -> 1961 bytes and from two indirect branches to
one. Every row positive (Canada +5.7%, Twitter +2.5%), byte-fed flat.

| document | before | after | sweep 1 | sweep 2 |
| --- | ---: | ---: | ---: | ---: |
| Canada, bulk | 561 MB/s | 593 MB/s | +5.70% | +5.70% |
| CITM catalog, bulk | 1342 | 1411 | +5.14% | +4.99% |
| GitHub events, bulk | 1108 | 1163 | +4.96% | +4.96% |
| Mesh, bulk | 436 | 456 | +4.59% | +4.59% |
| Twitter, 16 KB chunks | 918 | 958 | +4.36% | +4.13% |
| GSoC 2018, bulk | 2603 | 2693 | +3.46% | +3.23% |
| **Twitter, bulk** | **928** | **951** | **+2.48%** | **+2.48%** |
| LLM message, bulk | 2455 | 2505 | +2.04% | +2.04% |
| Twitter escaped, bulk | 607 | 615 | +1.32% | +1.65% |
| byte-fed canaries | — | — | flat | flat |

### Rejected: the same ladder in `parse`

*Recorded 2026-08-29.*

Four variants were tried in `parse`. Returning `(Int, State)` to feed the switch from a register
gained 1-3% on string documents but lost canada -4.81%, Mesh -8.49% and byte-fed 5-14%. Replacing
the table with a ladder lost about 5 points even at the smallest `parse` size, so branch structure,
not size, controls it: per-token state is predictable as a sequence (indirect predictor) but not as
binary tests (ladder). The structural-run attribution between branch removal and shrink remains
unsplit.

| variant | `parse` | dispatch | Twitter bulk | Twitter escaped, byte fed |
| --- | ---: | --- | ---: | ---: |
| HEAD | 967 | table, state from memory | — | — |
| register-feed | 1036 | table, state from register | **+1.29%** | -14.3% |
| register-feed, narrowed | 1053 | table, state from register | +1.18% | -11.8% |
| **+ ladder** | **1032** | **ladder**, state from register | **-4.31%** | -15.2% |
| + ladder, narrowed | 1064 | **ladder**, state from register | **-5.28%** | -20.9% |

### Rejected: the structural step's byte ladder

*Recorded 2026-08-29.*

Hoisting quote and digit ahead of `.value`'s byte switch made LLVM re-form the table for the
remaining arms (1961 -> 1979 bytes) and lost 1.5-3.9% across documents. Only the state ladder is in
the tree.

---

## The structural run is limited by its size, not by its iteration count

*Recorded 2026-08-29.*

`"key": "value"` costs three structural-run iterations, two of which only move one byte. Four
variants that removed them were built, and all four lost; how they lost settles the open size
versus branch question from the previous section.

| iteration | byte | state on entry | ladder rungs walked |
| --- | --- | --- | ---: |
| 1 | `"` | `.key` / `.firstKey` | 3 |
| 2 | `:` | `.afterKey` | 4 |
| 3 | `"` | `.value` | 1 |

### Reordering the ladder to match what the run actually sees

*Recorded 2026-08-29.*

Moving `.afterKey` up the ladder cut a member's compares from eight to six and lost 3-10% on
everything: `.afterValue`, demoted, is taken on every `}` and `]`, so canada lost 5.90%, and the
pure reorder grew the function 1961 -> 1997 bytes.

| benchmark | control | reordered | |
| --- | ---: | ---: | ---: |
| Fast Dictionary, bulk | 545 MB/s | 492 | **-9.72 / -10.26%** |
| Real Twitter, 16 KB | 957 | 899 | -6.06 / -6.12% |
| Real Canada, bulk | 593 | 558 | -5.90 / -5.90% |
| Real GitHub events, bulk | 1167 | 1102 | -5.57 / -5.59% |
| Real Twitter, bulk | 952 | 908 | **-4.62 / -4.68%** |
| Real GSoC 2018, bulk | 2691 | 2567 | -4.61 / -4.44% |
| Real Mesh, bulk | 457 | 436 | -4.60 / -4.18% |
| Real CITM catalog, bulk | 1408 | 1344 | -4.55 / -4.28% |
| Real Twitter escaped, bulk | 615 | 596 | -3.09 / -3.18% |

### Peeling the colon, two ways

*Recorded 2026-08-29.*

The key arm checks the byte after the closing quote and sets `.value` directly, either through the
whitespace scanner (+207 bytes, worse on every row) or a bare compare (+49 bytes, Twitter +1.58%
but canada and Mesh -3.7%). Documents that never execute the new code pay for it in proportion to
its size.

| benchmark | control | scanner (+207) | compare (+49) |
| --- | ---: | ---: | ---: |
| Real Twitter, bulk | 950 MB/s | 928 (-2.32 / -2.32%) | 965 (**+1.58 / +1.53%**) |
| Real Twitter, 16 KB | 957 | 916 (-4.28 / -4.19%) | 962 (+0.52 / +0.63%) |
| Fast Pretty printed, byte fed | 90 | 89 (-1.11 / -1.11%) | 92 (+2.22 / +1.67%) |
| Fast Long string, byte fed | 77 | 79 (+2.60 / +0.00%) | 79 (+2.60 / +1.30%) |
| Real CITM catalog, bulk | 1407 | 1308 (-7.04 / -6.85%) | 1397 (-0.71 / -0.43%) |
| Real GSoC 2018, bulk | 2687 | 2559 (-4.76 / -4.66%) | 2657 (-1.12 / -1.42%) |
| Real GitHub events, bulk | 1168 | 1101 (-5.74 / -5.66%) | 1149 (-1.63 / -1.54%) |
| Fast Dictionary, bulk | 538 | 503 (-6.51 / -6.45%) | 532 (-1.12 / -2.25%) |
| Real Mesh, bulk | 456 | 428 (-6.14 / -6.15%) | 439 (-3.73 / -3.74%) |
| Real Canada, bulk | 593 | 539 (-9.11 / -9.36%) | 571 (**-3.71 / -3.71%**) |

### The variant that removes more work and is slower

*Recorded 2026-08-29.*

Extending the peel through the value's opening quote makes `"key": "value"` one iteration instead
of three (+214 bytes), and it is 4.7 points slower than the colon-only peel on Twitter and ten on
CITM. Iteration count is not what this loop is paying.

| benchmark | control | peel colon (+49) | peel colon and quote (+214) |
| --- | ---: | ---: | ---: |
| Real Twitter, bulk | 951 MB/s | 966 (**+1.58 / +1.58%**) | 921 (**-3.15 / -3.11%**) |
| Real Twitter, 16 KB | 956 | 961 (+0.52 / +0.37%) | 908 (-5.02 / -5.29%) |
| Real CITM catalog, bulk | 1408 | 1397 (-0.78 / -0.43%) | 1264 (-10.23 / -9.91%) |
| Real Mesh, bulk | 457 | 438 (-4.16 / -3.74%) | 413 (-9.63 / -9.45%) |
| Fast Dictionary, bulk | 533 | 525 (-1.50 / -1.61%) | 493 (-7.50 / -7.28%) |
| Real GitHub events, bulk | 1169 | 1148 (-1.80 / -1.55%) | 1101 (-5.82 / -5.81%) |
| Real Canada, bulk | 593 | 571 (-3.71 / -3.55%) | 558 (-5.90 / -5.74%) |
| Real GSoC 2018, bulk | 2685 | 2651 (-1.27 / -1.23%) | 2561 (-4.62 / -4.78%) |
| Fast Pretty printed, byte fed | 90 | 92 (+2.22 / +2.22%) | 88 (-2.22 / -2.22%) |

### What the four say together

*Recorded 2026-08-29.*

Loss tracks growth of `consumeStructuralRun`, not work removed, which settles the earlier split
toward size. Standing constraint: anything added to the run is paid by every document (49 bytes
cost canada 3.7%), so the remaining `"key": value` cost has to come from the key path costing less.
Handing back the colon from `streamStringRun`'s register stays unbuilt, since no peel proved itself.

| variant | Δ size | work removed | Twitter, bulk |
| --- | ---: | --- | ---: |
| state ladder (landed) | **-167** | one indirect branch per byte | **+2.48%** |
| bare-compare colon peel | +49 | one iteration in three | +1.58% |
| ladder reorder | +36 | two ladder compares per member | -4.68% |
| scanner colon peel | +207 | one iteration in three | -2.32% |
| colon and quote peel | +214 | two iterations in three | -3.15% |

### The tests stayed

*Recorded 2026-08-29.*

`KeyColonFusionTests` and the key-rejection offset cases in `ErrorOffsetTests` outlive the variants:
they assert the full tree at every chunk boundary and byte by byte across colon spacing, value
shapes, escaped and long keys and malformed spellings, and that a rejected key reports its own
offset.

## String values and literals finish inside the structural run

*Recorded 2026-08-29.*

The saving came from the value path rather than the key path: the structural run already contains
the string scanner, so a token whose closing quote is in the chunk can be finished there without a
state change or a return to `parse`.

### What a member actually cost

*Recorded 2026-08-29.*

Profiling Twitter bulk showed every value ending the run, re-dispatching through `parse` and paying
`consumeStringRun`'s frame and prologues, and literals never fusing the comma; roughly a quarter of
all instructions were those transitions, not token work.

### The change

*Recorded 2026-08-29.*

`consumeStructural` tests for `"` once ahead of the state ladder and finishes any unescaped key or
value closed in the chunk with `streamStringRun`; `t` / `f` / `n` whole in the chunk are one 32-bit
compare. Cut or escaped tokens leave as before and byte-fed input never takes the new branches.
Twitter +11.8% p0, Literals +45.4%, GSoC -2.5%.

| benchmark | before | after | Δp0 | Δp50 |
| --- | ---: | ---: | ---: | ---: |
| Real Twitter, bulk | 1496 / 1458 | 1673 / 1619 | **+11.8%** | **+11.0%** |
| Real Twitter escaped, bulk | 1057 / 1037 | 1232 / 1205 | +16.6% | +16.2% |
| Real GitHub events, bulk | 1764 / 1746 | 1865 / 1826 | +5.7% | +4.6% |
| Real Canada, bulk | 966 / 944 | 990 / 960 | +2.5% | +1.7% |
| Real LLM message, bulk | 3780 / 3673 | 3860 / 3765 | +2.1% | +2.5% |
| Fast Literals, bulk | 643 / 629 | 935 / 911 | +45.4% | +44.8% |
| Real Mesh, bulk | 803 / 784 | 808 / 781 | +0.6% | -0.4% |
| Real CITM catalog, bulk | 2084 / 2037 | 2074 / 2013 | -0.5% | -1.2% |
| Fast Pretty printed users, bulk | 1147 / 1126 | 1126 / 1112 | -1.8% | -1.2% |
| Real GSoC 2018, bulk | 4160 / 4075 | 4058 / 3965 | **-2.5%** | -2.7% |
| every byte-fed row | | | ±1.4% | |

### The GSoC loss, and the fix that was measured and not kept

*Recorded 2026-08-29.*

GSoC's escaped values are scanned twice (in the run up to the backslash, then again by
`consumeStringRun`). A handoff at the backslash returned GSoC to flat but grew the run and cost
Twitter 2% and Pretty printed users 3-7%, so it was not kept; it is the first thing to revisit if the
run gets cheaper to grow.

### The cliff, named

*Recorded 2026-08-29.*

An `@inline(__always)` twin of `streamWhitespaceRunEnd` in the run measured -23..-28% on every text
payload: the SIL inliner stopped inlining `consumeStructural` and emitted a `bl` per structural byte.
Before trusting a structural-run number, check the specialised run's `bl` targets with `objdump`;
the six inline `throw` expansions are the budget to reclaim first.

---

## Stage-1 extraction: the census and the budget

*Recorded 2026-08-24.*

Pre-work for a two-pass design (classify a whole chunk, then walk positions instead of scanning
bytes): a corpus census and the cost of the extraction pass alone, measured in the benchmark-only
`Benchmarks/StageOneLab` C target with `Stage1 *` rows. The earlier bitmap microbench did not test
bits-to-indices and rules out neither direction.

### The census

*Recorded 2026-08-24.*

Index entries per 64-byte block over each corpus. Number-dense corpora would carry an index more
than half the document's size; string-heavy ones have 70-94% of blocks with nothing to stop at, so
the string mask alone is most of the information.

| corpus | str% | ws% | num% | entries | idx as %doc (u32) | entries/block p50 | blocks with 0 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| canada | 0 | 0 | 90 | 334,385 | 59% | 10 | 0% |
| mesh | 0 | 10 | 79 | 153,285 | 85% | 8 | 0% |
| citm_catalog | 13 | 71 | 7 | 162,594 | 38% | 6 | 0% |
| twitter | 59 | 26 | 2 | 73,362 | 47% | 8 | 13% |
| twitterescaped | 83 | 0 | 2 | 73,362 | 52% | 8 | 31% |
| github_events | 71 | 18 | 1 | 6,547 | 40% | 6 | 16% |
| gsoc-2018 | 89 | 8 | 0 | 109,969 | 13% | 0 | 70% |
| llm_message | 99 | 0 | 0 | 11,850 | 4% | 0 | 94% |

### The kernel and its verification

*Recorded 2026-08-24.*

`StageOneLab.c` restates simdjson's stage 1 for streaming (escape finder with carry, PMULL quote
parity, `tbl` classifier, NEON movemask, bits-to-indices) with state carried across windows and no
padding. A Swift scalar reference checks it over all corpora, boundary-crossing backslash runs and
500 seeded buffers before any row runs; the tables classify NUL as whitespace.

### The budget: what stage 1 costs against the parser it would tax

*Recorded 2026-08-24.*

Each pass's cost as a share of the current parser's time (p50 MB/s). A full index is ruled out on
string-heavy corpora (64% tax on gsoc); on canada and mesh it costs 18-22%, leaving stage 2 ~80% of
the budget for batched number parsing. The string mask (3-9% on slow corpora) stays alive as a
substrate if it buys back its tax.

| corpus | parser | string mask | full masks | index | tax: mask | full | index |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| canada | 869 | ~23,000 | 8,567 | 4,021 | 3.8% | 10.1% | 21.6% |
| mesh | 709 | ~23,000 | 8,559 | 4,009 | 3.1% | 8.3% | 17.7% |
| citm_catalog | 1,988 | ~23,000 | 8,735 | 5,643 | 8.6% | 22.8% | 35.2% |
| twitter | 1,451 | ~23,000 | 8,567 | 5,031 | 6.3% | 16.9% | 28.8% |
| twitterescaped | 1,055 | ~23,000 | 8,783 | 4,819 | 4.6% | 12.0% | 21.9% |
| github_events | 1,725 | ~23,000 | 8,783 | 5,503 | 7.5% | 19.6% | 31.3% |
| gsoc-2018 | 3,863 | ~23,000 | 8,743 | 6,071 | 16.8% | 44.2% | 63.6% |
| llm_message | 3,453 | ~23,000 | 8,567 | 7,399 | 15.0% | 40.3% | 46.7% |

### The window sweep, and what the L1 hypothesis actually earned

*Recorded 2026-08-24.*

With a synthetic stage 2, 32 KB windows win on all four corpora; whole-document costs 4-6% and 512B
costs 5-24% to per-window overhead. All corpora fit in the 12 MB L2, so this measured L1 vs L2, not
DRAM; no cliff on larger documents is claimed.

| corpus | 512B | 4KB | 32KB | 256KB | whole |
| --- | ---: | ---: | ---: | ---: | ---: |
| canada | 3,379 | 3,549 | **3,637** | 3,499 | 3,441 |
| citm_catalog | 4,599 | 4,883 | **5,115** | 4,971 | 4,911 |
| gsoc-2018 | 5,391 | 5,751 | **5,855** | 5,691 | 5,603 |
| twitter | 3,557 | 4,395 | **4,651** | 4,471 | 4,431 |

### What this stage of the experiment decides

*Recorded 2026-08-24.*

Ruled out: full-index two-pass as the general architecture, and 512B windows. Ruled in for a
vertical slice: tier 2 plus batched number parsing on number-dense corpora at 32 KB windows.
Undecided: whether tier 1's string mask pays as a substrate. Any of it sits behind a chunk-size gate
at `parse`; byte-fed is untouched.

## The windowed walk: first pass

*Recorded 2026-08-24.*

Stage 1 moved into `StreamParsingShims` as `stream_parsing_index_window` (u32 positions plus
`needs_scan` and `non_ascii` block bitmaps), with a consuming walk in `Fast/JSONParserWindow.swift`
behind a chunk-size gate in `parse`, off by default (`windowThreshold: .max`). The gate measured
clean (canada +0.1%, mesh +0.3%, byte-fed 0 to +3.6%) only once the loop stayed in `parse` and
`parse(byte:)` drove `dispatchOnce` itself; the dispatcher's functions are unchanged.

### The seam, and the bug it had first

*Recorded 2026-08-24.*

The walk hands a cut string, a number or literal reaching the chunk end, or an escaped key back to
the dispatcher for one step. Re-indexing from the handed-back position hung on a cut string; the fix
forces one `dispatchOnce` and resumes in the existing index past the dispatcher's cursor.

### Correctness

*Recorded 2026-08-24.*

`WindowedParserTests` compares every sink event from the dispatcher and the windowed path at the
same chunking across 58 documents; `StageOneIndexTests` pins the kernel against a scalar reference,
with NUL now rejected as a scalar. Full suite green.

### The measurement

*Recorded 2026-08-24.*

Windowed vs dispatcher, three interleaved rounds: only GitHub events gains (+4.8%); the rest lose
4-39%. The walk is 25-37% faster on structure-heavy corpora but loses it all to the index tax, and on
number-dense corpora it is not faster at all, which inverts the budget section's choice of canada
and mesh.

| corpus | dispatcher | windowed | delta | index share of dispatcher time | walk alone / dispatcher |
| --- | ---: | ---: | ---: | ---: | ---: |
| GitHub events | 1,784 | 1,869 | **+4.8%** | 32% | 0.63 |
| CITM catalog | 2,063 | 1,915 | -7.2% | 37% | 0.71 |
| Twitter | 1,485 | 1,422 | -4.2% | 30% | 0.75 |
| Mesh | 743 | 662 | -10.9% | 19% | 0.94 |
| Canada | 949 | 794 | -16.3% | 24% | 0.96 |
| Twitter escaped | 1,078 | 876 | -18.7% | 22% | 1.01 |
| GSoC 2018 | 4,227 | 2,801 | -33.7% | 70% | 0.81 |
| LLM message | 3,631 | 2,209 | -39.2% | 42% | 1.22 |

### What this decides, and what it leaves open

*Recorded 2026-08-24.*

The plain walk fails the parity floor on canada/mesh and lands gated off. The lever is the index:
extraction is roughly half of stage 1, and CITM needs the index at about 7 GB/s (from 5.6) to break
even. The windowed rows stay in the suite.

## Index cost: three moves, and what each one bought

*Recorded 2026-08-24.*

The three index-cost moves named above were built in sequence, each measured against the previous
build with the differential suite as the gate; the final table is a three-round interleaved A/B
against HEAD.

### The extraction loop was not unrolled

*Recorded 2026-08-24.*

The bits-to-indices `for (i < 8)` had compiled to a branching loop; spelled out as eight slots it is
six instructions per index with no branch. The non-ASCII flag became a `vmaxvq` reduce.

### Move 2, first form: the gap check — REJECTED as built

*Recorded 2026-08-24.*

Not indexing numbers and literals, with the walk skipping whitespace before every entry, gained
canada +10% but was rejected: CITM -13% and mesh -8%, because pretty-printed input ran a vector
whitespace scan per entry.

### Move 2, second form: index a scalar only when whitespace precedes it

*Recorded 2026-08-24.*

Indexing `scalar & (whitespace << 1)` makes the walk's gap check one load and compare: canada
+14.0%, GitHub +11.2%, mesh -6.9% (unexplained, open). A quote at bit 0 bug in the "all inside a
string" test was caught by the byte-soup reference.

| corpus | windowed before | after | delta |
| --- | ---: | ---: | ---: |
| canada | 794 | 905 | **+14.0%** |
| github_events | 1,869 | 2,079 | **+11.2%** |
| twitterescaped | 876 | 967 | +10.4% |
| twitter | 1,422 | 1,491 | +4.9% |
| gsoc-2018 | 2,801 | 2,925 | +4.4% |
| llm_message | 2,209 | 2,277 | +3.1% |
| citm_catalog | 1,915 | 1,962 | +2.5% |
| mesh | 662 | 616 | −6.9% |

### Move 1: the two-speed block

*Recorded 2026-08-24.*

Blocks that are string interior edge to edge take their flags from `vminvq`/`vmaxvq` and skip
classification and extraction: gsoc-2018 windowed +14.3%, llm_message +18.9%, others within ±1.4%.

### Move 3: routing sparse windows to the dispatcher

*Recorded 2026-08-24.*

A window after one averaging under 3 entries per block goes through `dispatchOnce` steps, with every
eighth window indexed regardless. gsoc-2018 and llm_message land at −5% against the dispatcher, from
−34/−39%.

### Where it stands, against HEAD (three rounds, interleaved)

*Recorded 2026-08-24.*

Windowed now wins on GitHub (+20.8%), breaks even on Twitter and loses 4-6% elsewhere, matching the
census; mesh bulk (-16.1%) is the open question, since 16 KB chunks run it at -3.0%. Gate off, the
dispatcher rows are within ±1% of HEAD, and 16 KB vs 32 KB windows measured within ±1%.

| corpus | dispatcher bulk | windowed bulk | delta | 16 KB chunks windowed vs dispatcher |
| --- | ---: | ---: | ---: | ---: |
| github_events | 1,780 | 2,151 | **+20.8%** | +19.7% |
| twitter | 1,504 | 1,514 | +0.7% | +1.6% |
| canada | 934 | 893 | −4.4% | −4.5% |
| gsoc-2018 | 4,219 | 3,973 | −5.8% | −4.2% |
| llm_message | 3,613 | 3,431 | −5.0% | −5.0% |
| citm_catalog | 2,081 | 1,965 | −5.6% | −6.4% |
| twitterescaped | 1,086 | 989 | −8.9% | −9.4% |
| mesh | 738 | 619 | −16.1% | **−3.0%** |
## Shape loops: the walk stops being a state machine

*Recorded 2026-08-24.*

Two speculative loops in `Fast/JSONParserShapes.swift` replace the walk's per-token
`(state, byte)` state machine for runs whose shape the index shows in advance. Each element is
pattern-checked from the index before any sink call, and the first off-pattern element returns
to the walk, which owns every grammar error. The differential suite gained 35 documents with no
change to the reference.

### Numeric array subtrees

*Recorded 2026-08-24.*

Per element: one byte test on the first byte, one on the separator, and `emitNumber` on the
known extent with no scan; a rejected extent falls back to the walk with nothing emitted. Canada
windowed 893 → 1,118 (+25%), Mesh 619 → 643 (+4%). Mesh was low because the loop was only
entered at `[`; also entering from the walk's comma arm inside an array took Mesh to 949 and
Canada to 1,180.

### Object members with scalar values

*Recorded 2026-08-24.*

Per member: quote, quote and colon loaded at known offsets, the key emitted in place, then a
scalar value and the separator; containers, escapes and malformed input fall back to the walk.
GitHub +21%, Twitter +25%, CITM +13%, Twitter escaped +11% against step 1. Step 1's ~3.5% cost
on object corpora (a call and two loads at every `[`) is buried, but would show on small
non-numeric arrays.

### Where it stands, against HEAD (three rounds, interleaved)

*Recorded 2026-08-24.*

| corpus | dispatcher bulk | windowed bulk | delta | 16 KB chunks windowed vs dispatcher |
| --- | ---: | ---: | ---: | ---: |
| github_events | 1,800 | 2,493 | **+38.5%** | +38.3% |
| mesh | 739 | 954 | **+29.1%** | +4.1% |
| canada | 942 | 1,198 | **+27.2%** | +26.8% |
| twitter | 1,504 | 1,826 | **+21.4%** | +20.7% |
| twitterescaped | 1,092 | 1,055 | −3.4% | −3.7% |
| citm_catalog | 2,093 | 2,003 | −4.3% | −3.4% |
| gsoc-2018 | 4,231 | 4,013 | −5.2% | −4.3% |
| llm_message | 3,643 | 3,435 | −5.7% | −5.1% |

With the gate off, dispatcher rows stay within ±0.6% of HEAD. The number-dense corpora gain
27–29% and the string-heavy ones lose 3–6%; CITM sits on the line. Mesh through 16 KB chunks
gains only +4% because a cut number hands the array to the dispatcher until the next window.
Open: interleaved digit accumulation, the Mesh chunk seam, and CITM.

## The number kernel lab: interleaving, single-pass validation, and where the cycles are

*Recorded 2026-08-24.*

`NumberKernelBenchmarks.swift` tests two kernels over the real number extents of four corpora:
interleaving consecutive numbers, and a single vector classification that merges validation
with parsing. Every number fits a "simple decimal" shape, but lengths differ (Canada p50 18,
Twitter 3). The table is MB/s of number bytes.

| corpus | current port | single pass (32 B classify) | paired | hybrid (≤8 port, ≤16 one vector, else 32 B) |
| --- | ---: | ---: | ---: | ---: |
| Canada (p50 18) | 1,559 | **1,887 (+21%)** | 1,962 (+26%) | **1,927 (+24%)** |
| Mesh (p50 4) | 1,226 | 1,109 (−9%) | 1,090 | 1,236 (+1%) |
| CITM (p50 9) | 1,855 | 1,290 (−30%) | 1,263 | 1,349 (−27%) |
| Twitter (p50 3) | 957 | 651 (−32%) | 707 | 853 (−11%) |

Interleaving gains only +4% on Canada: the out-of-order core already overlaps consecutive
numbers. The single-pass kernel wins 21–24% on long numbers and loses 27–32% on short ones,
because its ~10-cycle serial classification latency only amortizes past 16 digits. It is worth
taking only above 16 bytes and at least 32 bytes from the chunk end (~+10% on Canada's row).
Not built yet at this point.

### The third number path, landed

*Recorded 2026-08-24.*

`stream_parsing_decimal32` (static inline in StreamParsingShims.h) now handles extents longer
than sixteen bytes that lie at least 32 bytes inside the chunk; everything else takes
`emitNumber`. The differential suite gained long-decimal documents.

| corpus | windowed before | after | delta |
| --- | ---: | ---: | ---: |
| Canada | 1,198 | **1,362** | **+13.7%** |
| Mesh | 954 | 927 | −2.8% |
| Twitter | 1,826 | 1,847 | +1.2% |
| CITM | 2,003 | 2,000 | −0.1% |

Canada windowed is now +45% over the dispatcher. Mesh loses 2.8% because its 13–16 byte floats
mostly pay the length compare and gain nothing.

## Number batching in the sink protocol: step 1

*Recorded 2026-08-24.*

The Canada typed row ran at 117 MB/s against 942 raw, with about five retains and six releases
per number. The layer's cost is per event, so a 64-number batch event amortizes it.

### The shape

*Recorded 2026-08-24.*

Added `StreamNumberBatch` and a `numbers(_:)` requirement whose default unrolls into
`number(_:info:)`, plus a static `streamAcceptsNumberBatches` gate (default false). Without the
gate, batching cost raw Canada 7% and Mesh 18%; with it, the gated-off path matches the shipping
one (all rows within ±2.6%). A non-generic `parseNumber` would not inline even under
`@inline(__always)`.

### Where batches come from

*Recorded 2026-08-24.*

Only the numeric shape loop batches: it fills a 64-slot scratch and flushes at 64, before a
nested `[`, before `]` and before any fallback, so event order matches the document.
`WindowedParserTests` checks batch sizes, flattened streams and rejection offsets against the
dispatcher.

### The gate, removed

*Recorded 2026-08-24.*

`streamAcceptsNumberBatches` was dropped after one round: every sink gets `numbers` and the
numeric loop always batches. The raw benchmark sink now folds every `NumberInfo` field, because
reading only the magnitude had flattered unbatched rows by ~3%. The table is the ratio of
windowed to dispatcher.

| corpus | before | after |
| --- | ---: | ---: |
| Canada | 1.446 | 1.339 |
| Mesh | 1.244 | 1.390 |
| Twitter | 1.225 | 1.225 |
| CITM | 0.956 | 0.933 |

Mesh gains ~12% net, with `parseNumber` inlined via `@_transparent`. Canada loses ~5% on the raw
row from the fixed cost of the deferred round trip; that cost is accepted. CITM's −2.3% is
unattributed.

## Real-world throughput: the arc so far

*Recorded 2026-08-24.*

Three interleaved rounds against HEAD, p50 MB/s, raw sink. "first pass" is the delta from the
first windowed walk.

| corpus | KB | HEAD bulk | windowed bulk | delta | first pass | 16 KB chunks windowed |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| github_events | 64 | 1,836 | 2,489 | **+35.6%** | +4.8% | +37.0% |
| mesh | 707 | 747 | 1,015 | **+35.9%** | −10.9% | +1.6% |
| canada | 2,198 | 954 | 1,243 | **+30.3%** | −16.3% | +30.7% |
| twitter | 617 | 1,514 | 1,859 | **+22.8%** | −4.2% | +21.9% |
| twitterescaped | 549 | 1,095 | 1,047 | −4.4% | −18.7% | −4.8% |
| gsoc-2018 | 3,250 | 4,259 | 4,039 | −5.2% | −33.7% | −4.9% |
| llm_message | 1,045 | 3,647 | 3,403 | −6.7% | −39.2% | −6.8% |
| citm_catalog | 1,687 | 2,101 | 1,940 | −7.7% | −7.2% | −7.2% |

Number-heavy deltas are understated by ~2–3% because the benchmark sink now folds every
`NumberInfo` field. Layer rows are unchanged (±2%), since `PartialSink` does not take batches
yet. Mesh through 16 KB chunks still loses most of its gain at the chunk seam.

## Number batching, step 2: the layer takes the batch

*Recorded 2026-08-24.*

> **Removed.** `PartialSink` stopped calling `appendNumbers` when its batch decoder went in "The
> fusion series" (stage 4); `[Double]` and `[Int]` now take the `.arrayDouble` / `.arrayInt` leaf
> routes. The closure outlived its caller as dead code until `StreamSchema.appendNumbers`, the
> `_streamArrayNumberAppender` requirement and its two implementations were deleted. This section is
> history.

`StreamSchema.appendNumbers` and `PartialSink.numbers` let an array frame take a number batch in
one call, leaving the last number as the open element. `JSONStreamFormat` gained
`windowThreshold`. The appender's conversion first went through unspecialised generic code
(Mesh at half speed); making the two initialisers `@inlinable` fixed it. Typed layer, bulk:

| corpus | gate off | windowed | delta | retains per parse |
| --- | ---: | ---: | ---: | ---: |
| Mesh | 144 | **322** | **+124%** | 170 K → 33 K |
| Canada | 112 | 132 | +18% | 560 K → 449 K |
| Twitter | 636 | 750 | +18% | 13 K |
| GitHub events | 409 | 441 | +8% | 3.9 M |
| CITM catalog | 437 | 427 | −2% | 127 K |

Mesh more than doubles. Canada gains less because its inner arrays have two numbers each, so
the per-array frame push and pop dominates. GitHub's 3.9 M retains per parse are untouched.

### Unrolling the appender: measured, and left alone

*Recorded 2026-08-25.*

Unroll factors for the appender's commit loop, typed layer, windowed:

| unroll | Mesh | Canada |
| --- | ---: | ---: |
| 1 | **323** | **133** |
| 2 | 316 | 132 |
| 4 | 312 | 131 |
| 8 | 311 | 131 |

Each step up is slightly slower: consecutive conversions are independent and the core overlaps
them already. The plain loop stays.

## Event batching, step 1: the tax, measured

*Recorded 2026-08-25.*

Added `StreamEventRecord` (32 bytes), `StreamEventBatch` and `events(_:)` with a default that
unrolls. The walk records structurals, keys, clean strings, literals and numbers, and flushes at
256 records, at the window's end and before any direct emit. The differential suite gained an
`events`-overriding sink.

| row | before | after | delta |
| --- | ---: | ---: | ---: |
| GitHub events, raw windowed | 2,489 | 1,966 | **−21.0%** |
| Twitter, raw windowed | 1,859 | 1,547 | −16.8% |
| CITM, raw windowed | 1,940 | 1,626 | −16.2% |
| Twitter escaped, raw windowed | 1,047 | 968 | −7.5% |
| Canada / Mesh / GSoC / LLM, raw windowed | | | −0.6 / −1.4 / −3.5 / +0.9% |
| Twitter, layer windowed (default unroll) | 750 | 703 | −6.3% |
| GitHub, layer windowed (default unroll) | 441 | 419 | −5.0% |
| CITM, layer windowed (default unroll) | 427 | 400 | −6.3% |
| Canada / Mesh, layer windowed | 132 / 322 | 132 / 324 | 0 / +0.6% |

The tax is ~2 cycles per event (the record's store and reload). It reads as 21% on GitHub
because the counting sink's per-event work is an add, and as 5–6% on the layer. Whether
sink-side lookahead pays for it is left to step 2.

## Event batching, step 2: the sink takes the run

*Recorded 2026-08-25.*

`PartialSink.events` routes each key-plus-scalar pair under a key-matching object frame in
place, with one `matchField` and one apply. This drops the frame resolution, the strong
`ScalarTarget` schema copy and the string's three closure calls. Typed layer, bulk:

| corpus | gate off | events, default unroll | events, runs | vs gate off |
| --- | ---: | ---: | ---: | ---: |
| Twitter | 624 | 703 | **828** | **+32.7%** |
| GitHub events | 408 | 419 | **465** | **+14.0%** |
| CITM catalog | 436 | 400 | 433 | −0.7% |
| GSoC 2018 | 572 | 557 | 562 | −1.7% |
| Canada | 112 | 132 | 132 | +17.9% |
| Mesh | 142 | 324 | 323 | +127.5% |

Run routing adds 11–18% over the unrolled events on object corpora, and every layer row is at
or above the gate-off control. GitHub's retains did not move, so they are not the member
routing. The raw rows keep step 1's tax.

### Recovering the raw rows: what came back and what is inherent

*Recorded 2026-08-25.*

A whole-`string` record kind cut record traffic ~40% (GitHub raw windowed +11.5%, Twitter
+4.8%). Rewriting the consumer loop added +0.6% on CITM. Raw windowed rows remain 7–16% behind
pre-events on the object corpora. The residual is the record's store, load and dispatch
(~2 cycles per event), which only skipping the round trip removes.

### Separate methods instead of one event stream: measured

*Recorded 2026-08-25.*

Per-kind batches were tried instead: `numbers`, a new `members(_:)` with one 32-byte record per
member, and direct emission for everything else.

| raw windowed | pre-events | events (`.string` record) | member batches |
| --- | ---: | ---: | ---: |
| GitHub events | 2,489 | 2,193 (−12%) | 2,229 (−10%) |
| Twitter | 1,859 | 1,623 (−13%) | 1,617 (−13%) |
| CITM catalog | 1,940 | 1,639 (−16%) | 1,705 (−12%) |
| Twitter escaped | 1,047 | 973 (−7%) | 919 (−12%) |

Layer rows were the same. The API shape is not the cost; the round trip is, and the per-kind
form buys nothing.

### The leaner record: measured, and kept

*Recorded 2026-08-25.*

The single `events(_:)` came back with a 16-byte record. `end` is derived, and a number's
`NumberInfo` moves to a parallel side array read through `StreamEventBatch.info(of:)`.

| raw windowed | pre-events | 32-byte record | 16-byte record |
| --- | ---: | ---: | ---: |
| GitHub events | 2,489 | 2,193 | 2,177 (−0.7% / −12.5%) |
| Twitter | 1,859 | 1,623 | 1,636 (+0.8% / −12.0%) |
| CITM catalog | 1,940 | 1,639 | 1,655 (+1.0% / −14.7%) |
| Twitter escaped | 1,047 | 973 | 986 (+1.3% / −5.8%) |
| Canada | 1,243 | 1,227 | 1,239 (+1.0% / −0.3%) |

Raw rows move about 1% (noise) and layer rows +1.5–2.7%: the cost is the flush call, the
per-event `kind` branch and lost specialisation, not the record size. The 16-byte layout is kept
because it costs nothing. The remaining 12–15% raw tax on string-heavy corpora is the price of
the single requirement.

## One requirement: the legacy sink methods removed

*Recorded 2026-08-25.*

`events(_:)` (plus `streamFailure`) becomes the sole `StreamParseSink` requirement, replacing
eleven per-event methods and `numbers`; every parser path now records instead of calling.

### What changed

*Recorded 2026-08-25.*

The recorder moves onto the parser (JSONParserEvents.swift) and flushes at the end of every
`parse`/`finish`, before a rethrown error, when full, and after any record pointing into the
parser's buffer. The record grows to 20 bytes with a `source` (input, parser buffer, or inline
bytes) and an explicit `end`. `stringBegin` is recorded lazily, so a clean string is one record.
`numbers` is folded into `events`, `StreamNumberBatch` is gone, and rejection offsets are the
record's `end`. Test sinks conform through an `EventSink` adapter.

### What it cost, and what it took to get there

*Recorded 2026-08-25.*

The first build lost 10–28% on raw rows. Three defects were fixed: `emitNumber` falling out of
line, a `memmove` per `\u` escape, and non-`@inlinable` `StreamEventBatch` accessors. The counting
sink against the pre-events dispatcher:

| bulk, gate off | before | after | | 16KB chunks | before | after |
| --- | ---: | ---: | --- | --- | ---: | ---: |
| CITM catalog | 2,077 | 1,784 (−14%) | | CITM catalog | 2,067 | 1,770 (−14%) |
| Canada | 928 | 863 (−7%) | | Canada | 928 | 869 (−6%) |
| GSoC 2018 | 4,223 | 3,569 (−16%) | | GSoC 2018 | 4,203 | 3,509 (−17%) |
| GitHub events | 1,802 | 1,652 (−8%) | | GitHub events | 1,802 | 1,673 (−7%) |
| LLM message | 3,599 | 3,243 (−10%) | | LLM message | 3,555 | 3,225 (−9%) |
| Mesh | 730 | 704 (−4%) | | Mesh | 731 | 700 (−4%) |
| Twitter | 1,507 | 1,433 (−5%) | | Twitter | 1,504 | 1,427 (−5%) |
| Twitter escaped | 1,068 | 981 (−8%) | | Twitter escaped | 1,073 | 978 (−9%) |

Windowed against the 16-byte build: CITM +1% to Canada −14%. Canada's loss in the numeric arm's
schedule is unexplained; three fixes measured nothing.

### What it bought: the layer, without the gate

*Recorded 2026-08-25.*

Every `PartialSink` row with the window gate off (the default, byte-fed and small-chunk paths)
now gets batched routing:

| bulk discarding, gate off | before | after |
| --- | ---: | ---: |
| Mesh | 144 | 300 (+108%) |
| Twitter | 631 | 821 (+30%) |
| Twitter escaped | 455 | 533 (+17%) |
| Canada | 114 | 131 (+15%) |
| GitHub events | 411 | 449 (+9%) |
| CITM catalog | 438 | 476 (+9%) |
| GSoC 2018 | 587 | 623 (+6%) |
| LLM message | 706 | 694 (−2%) |

16 KB-chunk layer rows match. Windowed layer rows are flat to slightly up, since they already
had batches.

### The byte fed price

*Recorded 2026-08-25.*

Byte-fed rows lost much more than predicted: LLM message −41% raw / −33% typed, Twitter escaped
−26% / −25%. Each byte inside a string is delivered as a one-record batch per parse call (~80
instructions against ~5 for a direct call). The per-call flush is the contract; only the
constant can move.

## Outlined throws, and the whitespace inline they were blocking

*Recorded 2026-08-29.*

Typed throws are moved behind a static `@inline(never)` `JSONParser.fail(_:byteOffset:)`
returning `Never`, which takes `consumeStructuralRun` from 859 to 667 instructions. A method form
grew the run by copying `self` at every site. On its own the change is neutral. It let the
whitespace body inline into the run, using `@_transparent` on the step and scanners; `any(hit)`
had to be respelled through the `vmaxvq` shim.

| bulk, p50 MB/s | before | after | |
| --- | ---: | ---: | ---: |
| Twitter | 1435 | 1502 | **+4.7%** |
| GitHub events | 1645 | 1689 | +2.7% |
| GSoC 2018 | 3409 | 3493 | +2.5% |
| LLM message | 3279 | 3361 | +2.5% |
| Twitter escaped, byte by byte | 109 | 111 | +1.8% |
| Canada | 890 | 871 | **−2.1%** |
| Mesh | 733 | 728 | −0.7% |
| CITM / Twitter escaped / layer rows | | | −0.5…+1.1% |

Canada pays the extra register pressure (four splats) and gets nothing from the scan.

### The hit test as a table

*Recorded 2026-08-29.*

The four whitespace compares are replaced by a 16-entry `tbl` lookup on the low nibble (`and`,
`tbl`, `cmeq`), with 0x00 filler since 0xFF matched itself. `movi` sites drop 67 → 45 and most of
Canada's loss comes back.

| row | before | OR form | table form | table vs before |
| --- | ---: | ---: | ---: | ---: |
| Twitter, bulk | 1429 | 1493 | 1508 | **+5.5%** |
| GitHub events, bulk | 1631 | 1680 | 1733 | **+6.3%** |
| GSoC 2018, bulk | 3397 | 3499 | 3521 | +3.7% |
| LLM message, bulk | 3277 | 3361 | 3355 | +2.4% |
| CITM catalog, bulk | 1692 | 1689 | 1731 | +2.3% |
| Canada, bulk | 888 | 865 | 880 | −0.9% |
| Mesh, bulk | 732 | 727 | 728 | −0.5% |
| Fast Literals, bulk | 829 | 833 | 883 | +6.5% |
| Twitter escaped, byte by byte | 109 | 111 | 112 | +2.8% |
| Twitter / GSoC / LLM, raw windowed | 1542 / 3345 / 3143 | | 1562 / 3447 / 3205 | +1.3 / +3.0 / +2.0% |
| GitHub / CITM / Canada / Mesh, raw windowed | 2163 / 1669 / 1070 / 943 | | 2169 / 1677 / 1068 / 939 | +0.3 / +0.5 / −0.2 / −0.4% |
| Twitter / CITM / Canada, layer bulk | 820 / 364 / 354 | | 835 / 370 / 357 | +1.8 / +1.6 / +0.8% |
| layer windowed rows | | | | −1.3 … +1.4% |

The gain is on the bulk dispatcher. The windowed path barely moves because stage 1 already
skips its whitespace.

### The record repack, re-measured

*Recorded 2026-08-29.*

`t3code/tier1-record-repack` (5242a10: 16-byte record, hoisted cursor) was measured on the
merge. Twitter and byte-fed rows gained (Twitter escaped byte by byte +6…8%), while Canada
windowed lost 4–8% and CITM/GSoC layer 1–2%. Not landed.

## The sink in isolation: recorded batches, replayed

*Recorded 2026-08-29.*

The new `Sink` rows (`PartialSinkReplayBenchmarks.swift`) record every `StreamEventBatch` from
one bulk parse and replay them into a sink with no parser in the loop. This separates the
sink's cost from the parser's. Batch boundaries are the parser's own, parser-buffer bytes are
copied out, and an `@_spi(Benchmarks)` initialiser was added. Four rows per recording: null
sink, counting sink, `PartialSink`, and `PartialSink` fed everything as one batch.

### The recording is exact, and the harness costs nothing

*Recorded 2026-08-29.*

Retain and malloc counts match the typed `Real` rows on every corpus except GSoC, which differs
because of the wrapper. The null floor is ~2 ns per batch, so the sink rows read as absolute
numbers.

### Composition, and the fact it establishes

*Recorded 2026-08-29.*

"Predicted" is `1 / (1/typed − 1/raw)`, the sink-only throughput that would add up to the typed
row.

| corpus | raw bulk | typed bulk | predicted sink | replayed | one batch | counting replayed | events | ns / event |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Twitter | 1,519 | 848 | 1,920 | **1,623** | 1,645 | 11,000 | 32 K | 12.0 |
| Twitter escaped | 1,055 | 521 | 1,029 | **939** | 937 | 6,899 | 65 K | 9.2 |
| Canada | 898 | 353 | 582 | **539** | 541 | 6,883 | 221 K | 18.9 |
| CITM catalog | 1,740 | 362 | 457 | **440** | 437 | 10,000 | 82 K | 47.6 |
| GSoC 2018 | 3,515 | 600 | 723 | **826** | 818 | 29,000 | 69 K | 58.8 |
| GitHub events | 1,727 | 442 | 594 | **590** | 588 | 13,000 | 3 K | 40.0 |
| LLM message | 3,367 | 678 | 849 | **835** | 836 | 35,000 | 29 K | 43.5 |
| Mesh | 737 | 438 | 1,080 | **944** | 967 | 8,583 | 80 K | 9.6 |

The parser and sink are additive: replayed lands within 4–15% of predicted, with no overlap. On
Twitter neither half fits the 350 µs budget for 1,800 MB/s. Batch seams cost the sink nothing
(one batch within ±2%). `PartialSink` costs 9–59 ns per event against 1–2 for counting, highest
on strings and dynamic keys.

### One route per row

*Recorded 2026-08-29.*

Synthetic shapes, each exercising one sink route, recorded and replayed the same way:

| shape | route | events | MB/s | ns / event | mallocs | retains | releases |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| int fields | `matchField` + `applyNumber` into a field | 142 K | 303 | 21.3 | 261 | 144 K | 145 K |
| int fields, no key matches | `matchField` miss, value ignored | 143 K | 530 | 12.0 | 261 | 80 K | 81 K |
| string fields | `matchField` + `applyString` into `String` | 85 K | 141 | 76.9 | 167 | 290 K | 370 K |
| double array | `appendNumbers`, long runs | 40 K | 1,851 | 9.4 | 1,263 | 2 K | 4 K |
| double pairs | `[[Double]]`: a frame per pair, runs of two | 77 K | 104 | 90.9 | 21,000 | 161 K | 222 K |
| container churn | `enterField`, push, pop, three deep | 119 K | 151 | 20.0 | 386 | 120 K | 121 K |
| dictionary | `enterKey` into `[String: Int]` | 39 K | 180 | 47.6 | 43 | 60 K | 60 K |

Routes that allocate nothing still pay a retain/release per event, from calling closures stored
on the schema. A matched int member costs 21 ns and an ignored one 12. A short `String` field
costs 77 ns, the most expensive route. `[Double]` costs 9.4 ns, and a dictionary member 48.

### What this changes about the next step

*Recorded 2026-08-29.*

A fused typed path is now judged route by route against this table: an int member has to beat
21 ns, a string member 77, a double 9.4. Closure dispatch is the largest cost, then strings.

## The field table: the sink's object routes as data

*Recorded 2026-08-30.*

The `matchField`/`applyNumber` closure pair is replaced by a table (`StreamFieldTable.swift`).
Each key gets one entry with its first word and length, the member's kind and byte offset in the
`Partial`, and a field identifier for kinds the table cannot write itself.

### What the macro emits, and what resolves it

*Recorded 2026-08-30.*

The macro emits one `StreamField` per key. An overload set (`_streamFieldRoute`) resolves the
kind the same way `streamApply` would apply the member. Offsets come from pointer arithmetic
over a prototype (`_streamFieldOffset`), because key paths do not compile under Embedded Swift.
`custom` and `container` entries still go through the generated switches, and hand-written
schemas keep `matchField`.

### What the sink does with it

*Recorded 2026-08-30.*

Under a `.table` frame the key is matched by a linear scan of first word and length. The scalar
is written by kind: a typed store at `storage + offset`, an in-place `StreamString` append, or
the erased inline-string append.

### The retain that was not the closure's

*Recorded 2026-08-30.*

The first build kept every retain. The cost was loading the `unowned(unsafe)` schema (and the
table's class reference) into strong parameters, not the closure context. The table path now
reads raw views through the frame and passes member addresses, so int-field retains fall 144 K →
16 K.

### Measured

*Recorded 2026-08-30.*

Three interleaved rounds against 5648255, best p0 and median p50.

| row | base p0 / p50 | table p0 / p50 | Δ p50 | retains |
| --- | ---: | ---: | ---: | ---: |
| Sink synthetic int fields | 314 / 303 | 870 / 843 | **+178%** | 144 K → 16 K |
| Sink synthetic int fields, no key matches | 551 / 535 | 951 / 926 | +73% | 80 K → 16 K |
| Sink synthetic string fields | 150 / 145 | 230 / 221 | +52% | 290 K → 170 K |
| Sink synthetic container churn | 157 / 153 | 221 / 214 | +40% | 120 K → 72 K |
| Sink Twitter | 1,697 / 1,649 | 2,295 / 2,223 | +35% | 11 K → 4 K |
| Sink GitHub events | 605 / 588 | 801 / 781 | +33% | 4 K → 2 K |
| Sink Twitter escaped | 963 / 933 | 1,220 / 1,186 | +27% | 12 K → 5 K |
| Sink GSoC 2018 | 859 / 830 | 1,043 / 1,005 | +21% | 49 K → 16 K |
| Sink CITM catalog | 460 / 445 | 538 / 517 | +16% | 124 K → 85 K |
| Sink LLM message | 854 / 830 | 947 / 915 | +10% | 12 K → 10 K |
| Sink Canada / Mesh / double array / double pairs / dictionary | — | — | +0.2 / 0.0 / +0.2 / +1.9 / −1.6% | unchanged |
| Real GitHub events - bulk discarding | 451 / 438 | 549 / 530 | **+21%** | |
| Real Twitter - bulk discarding | 862 / 839 | 999 / 976 | +16% | |
| Real GSoC 2018 - bulk discarding | 623 / 596 | 716 / 686 | +15% | |
| Real Twitter escaped - bulk discarding | 539 / 525 | 612 / 596 | +14% | |
| Real CITM catalog - bulk discarding | 377 / 363 | 428 / 411 | +13% | |
| Real LLM message - bulk discarding | 687 / 664 | 744 / 723 | +9% | |
| Real Canada / Mesh - bulk discarding | 365 / 352, 447 / 434 | 367 / 356, 448 / 431 | +1.1 / −0.7% | |
| every `Real <x> - bulk` (raw) | | | −0.8 … +1.9% | |

An int member is now 7.6 ns (was 21.3) and a missed key 7.0 (was 12.0). Raw rows are flat.
Canada, Mesh and the dictionary row do not take an object route and do not move.

### What is left on the closures

*Recorded 2026-08-30.*

Still left: container entry (`enterField`, `appendElement`, `enterKey`), array elements and
dictionary values on the old path, `StreamString`'s own append cost (strings now 47 ns), and the
linear key scan.

## Container entry as data: the frame is the entry

*Recorded 2026-08-30.*

Entering a container went through closures that built a strong-referenced `StreamFrame`,
costing two retain/release pairs per container open. This section removes them.

### What changed in the contract

*Recorded 2026-08-30.*

A `container` table entry carries its child schema and an optional `prepare`, called only to
materialise an optional or reserve capacity. The generated `streamEnterField` switch is gone.
`appendElement`/`enterKey` return the slot, with the element schema as data on the parent.
`InlineArray` elements are addressed by stride with no call. `streamContainerFrame` became
`_streamContainerPrepare`.

### Bits, not references

*Recorded 2026-08-30.*

`if let` on an `unowned(unsafe)` optional formed a strong temporary, so the first build kept
every retain. Child schemas are now stored as object addresses (`schemaBits` and friends) and
bit-cast into the frame's unowned field, which leaves `valueTarget`'s table branch with no ARC.

### Measured (3 rounds interleaved, p50, vs 113ae98)

*Recorded 2026-08-30.*

| Row | Before | After | Δ |
|---|---|---|---|
| Sink synthetic container churn | 216 MB/s (14.5 ns/ev) | 285 (11.0) | +32% |
| Sink synthetic dictionary | 181 (41.7 ns) | 212 (35.6) | +17% |
| Sink synthetic int fields | 851 (7.8 ns) | 949 (7.0) | +12%, retains 16K → 8K |
| Sink synthetic int fields, no key matches | 933 | 1064 | +14% |
| Sink CITM catalog | 528 | 573 | +8.5%, retains 85K → 63K |
| Sink Twitter / Twitter escaped / GitHub | 2233 / 1192 / 781 | 2303 / 1228 / 803 | +3% each |
| Sink GSoC / LLM / Mesh / Canada | | | +1.5 / +1.6 / +0.3 / +0.4% |
| Real CITM catalog - bulk discarding | 420 | 446 | +6.2% |
| Real GitHub events - bulk discarding | 536 | 549 | +2.4% |
| Real Twitter escaped - bulk discarding | 599 | 610 | +1.8% |
| Fixed array booleans / numbers / objects / composite - inline | 60 / 63 / 143 / 120 | 70 / 73 / 164 / 137 | +17 / +16 / +15 / +14% |
| Fixed array * - dynamic | | | +3..+8% |
| Real * - bulk (raw parser) | | | −1.1..+2.3%, code untouched |

Int fields gain 12% because each row is an array element open. Canada, Mesh and double pairs do
not move: their cost is the element open itself and the number run.

## Known scalar kinds: elements, values, lanes and slots as typed stores

*Recorded 2026-08-30.*

Scalars arriving at a container (array element, dictionary value, SIMD lane, `InlineArray`
slot) went through a strong `ScalarTarget` and the child's `applyNumber` closure, two retain
pairs per value. They now take typed stores.

### The contract

*Recorded 2026-08-30.*

Scalar schemas declare `scalarKind`/`scalarOptional`. Container schemas cache `elementKind`,
and SIMD schemas name their lane kind. The frame carries `routeBits` in one word; scalar entry
points test one mask and branch to an outlined typed path (`knownScalarSlot()` plus
`storeNumber`/`storeBoolean`/`storeNull`).

### Three things the measurements caught

*Recorded 2026-08-30.*

1. A byte test ahead of the `StreamString` chunk append cost LLM 3% and GSoC 2.4%; moving it
   after the append fixed both.
2. Copying three bytes at push instead of one word drifted every corpus 1–3%. The packed word
   also needed a bit-cast decode, because `init(rawValue:)` doubled `number`'s size.
3. `ScalarTarget` nested in the generic `PartialSink<Root>` lowered to a value-witness destroy
   (Leaf Array String −22%); moving it to file scope fixed it.

### Measured (3 rounds interleaved, p50, vs 9d706cd)

*Recorded 2026-08-30.*

| Row | Before | After | Δ |
|---|---|---|---|
| Sink synthetic dictionary (`[String: Int]`) | 209 MB/s (36 ns/ev) | 256 (29) | +22.5%, retains 40K → 20K |
| Leaf Dictionary Optional Int / Array Optional Int | 40 / 21 | 44 / 23 | +10% / +9.5% |
| Leaf Dictionary Double | 57 | 59 | +3.5% |
| Inline string Array 32/64/128 short, 128 medium | 34 / 33 / 28 / 217 | 40 / 40 / 33 / 253 | +17..+21%, retains 8K → 2K |
| Inline string Dictionary 32 short | 47 | 53 | +13% |
| Fixed array booleans / numbers / strings - inline | 70 / 72 / 40 | 87 / 82 / 48 | +24% / +14% / +20% |
| Fixed array composite / composite 64B - inline | 136 / 106 | 155 / 118 | +14% / +11% |
| Sink CITM catalog | 564 | 579 | +2.7% |
| Leaf Nested SIMD2 Double | 210 | 214 | +1.9% (lanes through the kind path) |
| Leaf Array/Dictionary String, Bool, Double, Int | | | −0.3..+0.5% |
| Sink Twitter escaped | 1203 | 1179 | −2.0% (typed row −0.3%) |
| Real * (raw and typed) | | | within ±1.6% |

Left on closures: `custom` scalars, hand-written `enterField`, the `appendElement`/`enterKey`
calls and the number-run appender. Canada and Mesh's remaining cost is the element open in
`StreamArray<StreamArray<Double>>`, which is a container design question.

## The block key match: measured, and not kept

*Recorded 2026-08-30.*

Tried an arm64 NEON block key match that compares eight packed entries at once, in place of the
linear scan. Four variants, three interleaved rounds each against 9d706cd:

| Variant | 48-member last / undeclared | int fields | no key matches | Twitter sink / escaped | churn |
|---|---|---|---|---|---|
| block on every table | +7% / +8% | +2.4% | **+30%** | +1.9% / −3% | −4.3% |
| scan for ≤2 entries, block above | +7% / +8% | 0% | +15% | −0.2% / −2.9% | −1.4% |
| scan for ≤8 (over the packed arrays) | +7% / +7% | −4.7% | +5.6% | +1.7% / −1.1% | −1.1% |
| scan for ≤8 (over the entries), block outlined, views last in the class | +7% / +6% | −5.7% | −4.0% | −1.9% / −2.6% | −2.1% |

Not kept. The block is a ~20-cycle dependent chain, while a well-predicted scan retires an entry
every couple of cycles, so the block only wins past eight entries. A `count <= 8` branch also
made LLVM unroll the scan eight times. A −4 to −6% residual stayed unexplained, and real models
declare eight members or fewer. A perfect hash would be the form for wide objects; the code was
not committed.

## The fused slice: the seam priced before the protocol is touched

*Recorded 2026-08-30.*

Measures what the record/replay seam costs, route by route, with no protocol change: a private
loop calls the sink's internals directly at the lex points.

### What the slice is

*Recorded 2026-08-30.*

`FusedParseExperiment.swift` (`parseFusedDocument`, `@_spi(Benchmarks)`) runs the real kernels
and calls the sink's routing where the recorded loop writes a record. Two routes are fused:
table-object members and `[Double]` runs. Everything else delegates to single-token internals.
It handles one chunk only, with no escapes, and `FusedParseTests` checks it differentially.

### Two codegen findings before any honest number existed

*Recorded 2026-08-30.*

1. Generic over `Root`, the loop materialised `PartialSink<Root>` metadata at thirteen sites.
   Making it concrete over a phantom `FusedSliceRoot` gained ~+30%, so fusion needs the generic
   parameter out of the hot loop, not per-model specialisation.
2. `StreamArray.commit` would not inline into the larger loop (+6% measured where the real figure
   was +22%), so it got a forced-inline clone, `fusedCommitDouble`.

### Measured (3 rounds interleaved vs 31aaa61, best-of-3 p0 wall clock)

*Recorded 2026-08-30.*

"Increment" is the row minus the raw counting row, per value written.

| payload | raw counting | recorded parse | fused parse | sink increment | E2E |
|---|---:|---:|---:|---|---:|
| double array | 548.3 us | 889.7 us | 731.4 us | 8.54 -> **4.58 ns/number** | **+21.6%** |
| int fields | 1583.2 us | 2240.4 us | 1578.2 us | 10.27 -> **-0.08 ns/member** | **+42.0%** |
| int fields, no key matches | 1583.2 us | 2131.2 us | 1449.5 us | 8.56 -> **-2.09 ns/member** | **+47.0%** |

Corpus and replay rows against HEAD are flat. A table member's sink cost is all seam (fused
increment ≈ 0). A double's residual is the conversion, with the seam 46% of the number route. A
missed key is cheaper than counting.

### What this licenses

*Recorded 2026-08-30.*

Fusing removes half to all of the sink's per-value cost on the dominant routes. It is the first
credible route under the ceiling. Strings, escapes, chunk cuts and the byte-fed path are not
priced yet. The proposed design is one protocol with per-token primitives, with batching as an
optional transport.

## The fusion series: per-token emission lands, the recorder is deleted

*Recorded 2026-08-30.*

Five commits replace batched transport with a per-token protocol. Batching becomes an opt-in
adapter, and `commit()` is the only lifetime hook beyond the tokens.

### The stages, each gated by a clean interleaved A/B

*Recorded 2026-08-30.*

Stage 0: `PartialSink` drops its phantom `Root` (flat, `Sink Twitter escaped` +14.6%). Stage 1:
the eleven per-token methods become `StreamParseSink`, plus a whole-string form and a no-op
`commit()` (flat). Stage 2: batching moves into a `StreamEventBatchingSink` adapter. Stage 3: the
parser's choke points call the sink's per-token methods directly, and `StreamArray.commit` is
forced inline. Stage 4: `events()`, the batch decoder, the event scratch and the replay
benchmarks are deleted.

### What stage 3 measured (vs stage 2, 3 clean interleaved rounds, best-of-3 p0)

*Recorded 2026-08-30.*

| row | Δp0 | note |
|---|---:|---|
| Real Canada - bulk discarding | **+42.8%** | retains 115K → 3K: the per-number schema retain is gone |
| Real Twitter - bulk discarding | **+20.0%** | 1027 → 1232 MB/s |
| Real CITM catalog - bulk discarding | **+20.0%** | retains 63K → 42K |
| Real Twitter escaped - bulk discarding | +12.7% | |
| Real LLM message / GSoC / GitHub | +7.0 / +6.4 / +5.3% | string-heavy: `String` construction still dominates |
| Real Mesh - bulk discarding | +0.7% | retains 10K → 2K |

Raw rows gain too (Twitter +19.6%, CITM +22.1%). Byte-fed rows gained the most (+8% to +99%,
`Fast Long string - byte by byte` 228 → 453 MB/s) with no regressions. The assembly shows
per-sink specialisations, no witness or metadata calls, and smaller hot functions.

### What composition means now

*Recorded 2026-08-30.*

The additive parser-plus-sink ledger no longer applies, because there is no seam left. Known
residuals: the `[Double]` run is ~10% behind the old bulk appender (`Fused synthetic double
array` 791 → 712 MB/s, the one regression), strings still pay `String` construction, and
ignored-subtree emission is deferred to stage 5.

## Stage 5: container dispositions — skipped subtrees run at structural speed

*Recorded 2026-08-31.*

`beginObject()`/`beginArray()` now return a `StreamContainerDisposition` (`.stream`/`.skip`,
`@nonexhaustive`). A subtree the sink does not need is scanned to its close instead of parsed.
The sketched `.wholeValue` case is deferred.

### The contract, and why it is advisory

*Recorded 2026-08-31.*

`.skip` is advisory: replay and the batching adapter may ignore it and deliver everything. The
close is always delivered, so a skipping sink stays balanced. The requirement is deliberately
not defaulted, so a conformer's `Void` implementation cannot shadow it silently.

### What a skipped interior still validates

*Recorded 2026-08-31.*

The skip scanner (JSONParserSkip.swift) still tracks brackets and the 64-deep cap, rejects
control bytes, validates UTF-8, and reduces numbers to their byte class. Three parser states
carry a skip across chunks. Fixed bug: a cut number can resume at `.`, `+` or `E`. `PartialSink`
answers `.skip` only for a container under an unmatched key.

### Measured (3 clean interleaved rounds vs 3d13c11, best-of-3 p0 / median p50)

*Recorded 2026-08-31.*

| row | Δp0 | Δp50 | note |
|---|---:|---:|---|
| Real Twitter - bulk discarding | **+21.9%** | +21.2% | 1233 → 1503 MB/s; retains 4K → 1K |
| Real Twitter escaped - bulk discarding | **+18.0%** | +18.9% | |
| Real GitHub events - bulk discarding | **+13.1%** | +13.5% | |
| CITM / LLM / GSoC / Canada / Mesh typed | −0.4..+0.8% | | few or no undeclared subtrees |
| raw rows, whole corpus | −2.0..+3.1% | | non-skipping sinks: pure layout drift |

Byte-fed and chunked rows are flat to positive. On the new nested-miss synthetic the skip is
+41% and the typed path reaches 80% of the structural-scan floor. Non-skipping sinks'
`consumeStructuralRun` is byte-identical. Typed Twitter is at 1503 MB/s against the ~1,800
ceiling.

## StreamString adaptive block growth — the allocator leaves the string-heavy typed path

*Recorded 2026-08-31.*

A census showed byte storage was ~47% of typed GSoC and ~63% of LLM message (one allocation per
512 sealed bytes), not `String` construction. Sealed `StreamString` blocks now double from 512
to the 8 KiB cap, with closed-form positions (`sealedPosition(of:)`). The first overflow append
sizes the start like a `streamReserve` hint. The tail shift is cached in `storageBits`, which
fixed a byte-fed −6..−17%, and `promoteSizedInlineStorage` is outlined to avoid the inlining
cliff.

### Measured (3 clean interleaved rounds vs 7505e6a, best-of-3 p0 / median p50)

*Recorded 2026-08-31.*

| row | Δp0 | Δp50 | note |
|---|---:|---:|---|
| Real LLM message - bulk discarding | **+22.9%** | +26.9% | 833 → 1024 MB/s; mallocs 4744 → 2913 |
| Real GSoC 2018 - bulk discarding | **+6.9%** | +6.9% | 13,000 → 11,000 mallocs; escape-fragmented, so the ramp, not the sizing, does the work |
| Stream Long string - discarding (byte-fed) | **+6.6%** | +6.8% | |
| Twitter / Twitter escaped / CITM / Canada / Mesh / GitHub / Qwen typed | −0.9..+0.9% | | |
| raw rows, byte-fed set | flat | | worst p0 −2.2% (nested-miss drift, raw row drifts the same) |

`consumeStringRun` is byte-identical and no specialisation was lost. Hinted LLM still leads
(1255 vs 1024). Remaining: per-fragment append overhead and CITM's dictionary machinery.

## The small-payload fixed cost — three ARC leaks leave the typed layer

*Recorded 2026-08-31.*

The Qwen rows ran at 9–17% of raw. A clean profile blamed whole-tree copy/destroy, a
value-witness destroy per string and a retain pair per scalar, and one commit fixed all three. A
consuming `PartialsStream.finishValue()` moves the tree out. `ScalarTarget` stores `schemaBits`
and uses `_withUnsafeGuaranteedRef` (the `unowned(unsafe)` and computed-property forms both
failed). `StreamArray.drainPending` moves the payload bitwise instead of copying it.

### Measured (3 clean interleaved rounds vs 84b1c5a, best-of-3 p0 / median p50)

*Recorded 2026-08-31.*

| row | Δp0 | Δp50 | note |
|---|---:|---:|---|
| Real Qwen 3 search tool call - bulk discarding | **+43.9%** | +39.5% | 132 → 190 MB/s |
| Real Qwen 3 structured response - bulk discarding | **+37.1%** | +35.6% | retains 1K → ~0 |
| Real Qwen 3 workspace edit tool call - bulk discarding | **+33.3%** | +33.2% | |
| Real CITM catalog - bulk discarding | **+14.9%** | +11.9% | retains 42K → 21K |
| Real GitHub events - bulk discarding | **+10.3%** | +8.4% | |
| Real LLM message - bulk discarding | **+9.8%** | +7.4% | retains 6K → 2K |
| Real Twitter - bulk discarding | **+5.6%** | +3.5% | retains → ~0 |
| GSoC / Twitter escaped discarding | +3.3% / +3.7% | | |
| Canada / Mesh discarding | +0.6 / −1.0% | −2.5 / −1.5% | number-heavy; the two rows the changes barely touch |
| raw rows (all) | flat | | ±0.2%, drift ±1.9% |
| Fused nested miss - fused parse | +12.4% | +11.8% | retains 12K → 6K |
| Stream Array of structs (byte-fed, typed) | +24..+46% | | view read per 16B +45.7% |
| Scaling 10/400 users - discarding | +25.8 / +27.7% | | |
| Fast * - byte by byte (raw) | −2..−7% | | every executed body instruction-identical to base (verified per symbol); code-placement drift on the alignment-sensitive rows |

Clean harness: structured 34.5 → 27.8 µs per parse, workspace edit 51.0 → 42.2. Remaining
overhead in profile order: memmove, the key scan, the destroy of the returned tree, array-growth
malloc, and the `appendElement` closure pair.

## Stream reuse — `reset(to:)` and `finishValue(resettingTo:)`

*Recorded 2026-08-31.*

> **Renamed.** `finishValue(resettingTo:)` is now `finishAndReset(to:)`, and the consuming
> `finishValue()` is `finishPartial()`. `finish()` consumes the stream too, and returns the model:
> the moved partial through `init?(streamPartial:)`, throwing `StreamParsingError.incompleteValue`
> when that fails. No public finish leaves a finished stream behind, so `parserFinished` is internal.

Added `reset()` on the parser and sink and `PartialsStream.reset(to:)`, which keep allocations
and allow recovery after a thrown parse, plus the looping `finishValue(resettingTo:)`. It is not a
throughput lever: the reused Qwen rows were flat, with identical mallocs, because per-token sink
work dominates.

## The last closure pairs — guaranteed-ref scopes on the frame routes

*Recorded 2026-08-31.*

`BorrowedFrame.withSchema` wraps closure calls through a frame's schema in
`_withUnsafeGuaranteedRef`. This removes the context retain pair per `appendElement`,
`enterKey`, `enterField` and `matchField` call. Also tried and REJECTED: a one-entry key-match
predictor, which hit but still cost ~1% on Twitter, CITM, LLM and GSoC because the predicted scan
over ≤8 entries is already free. Nothing goes in front of that scan.

### Measured (3 clean interleaved rounds vs be975c0, best-of-3 p0 / median p50)

*Recorded 2026-08-31.*

| row | Δp0 | Δp50 | note |
|---|---:|---:|---|
| Real CITM catalog - bulk discarding | **+5.5%** | +5.3% | retains 21K → 11K; the per-key `enterKey` pair |
| Fused synthetic int fields / nested miss (fused + recorded) | +5.5..+9.0% | | replay retains 8K/6K → 0 |
| Real Qwen 3 workspace edit / structured - bulk discarding | +2.5% / +2.0% | | retains 122→26 / 96→60 per parse |
| Stream Array of structs (byte-fed, typed) | +6..+11% | | |
| Scaling 10/400 users - discarding | +1.9 / +2.5% | | |
| GitHub / Twitter escaped discarding | +1.1 / +1.0% | | LLM retains 1687→1051, Canada 1993→1512 |
| Twitter / LLM / GSoC / Canada / Mesh discarding | ±0.3% | | |
| raw rows | flat | | Qwen search raw p0/p50 flipped −9.9/+8.9 — the documented bimodal row |
| Fast * byte-fed (raw) | ±2% mixed | | no uniform pattern |

## Performance ceiling analysis: current M1 Pro

*Recorded 2026-09-01.*

A planning model of throughput ceilings on this host, keeping the raw event boundary separate
from the typed materialization boundary.

### Scope and host normalization

*Recorded 2026-09-01.*

The host is an M1 Pro (6P+2E, 32 GiB, 128 KiB L1D, 12 MiB L2 per cluster). Cycle figures assume a
nominal 3.2 GHz. DRAM bandwidth is not the limit; cache residency, branches, indirect calls and
writes are.

### What the two boundaries include

*Recorded 2026-09-01.*

The raw benchmark is the parser plus an event-producing sink through `StreamEventBatch`. The
typed benchmark (`streamBulkDiscarding`) adds `PartialSink` routing and materialization without
snapshots. The event batch is mandatory on both paths.

### Current representative throughput

*Recorded 2026-09-01.*

Approximate p50 bulk results (2026-08-29), with `cycles/byte = 3200 / MB/s`.

| Boundary and shape | Throughput | Approx. cycles/byte |
| --- | ---: | ---: |
| Raw, Twitter, 631 KiB | 1,515 MB/s | 2.11 |
| Typed, Twitter, 631 KiB | 847 MB/s | 3.78 |
| Raw, Twitter escaped, 562 KiB | 1,050 MB/s | 3.05 |
| Typed, Twitter escaped, 562 KiB | 515 MB/s | 6.21 |
| Raw, Canada, 2.25 MiB | 866 MB/s | 3.70 |
| Typed, Canada, 2.25 MiB | 351 MB/s | 9.12 |
| Raw, byte-by-byte Twitter | 111 MB/s | 28.8 |
| Typed, byte-by-byte Twitter | 89 MB/s | 36.0 |

Chunking is close to flat; byte-by-byte is a latency mode, not a bulk target. The long-ASCII
scanner reaches ~13,000 MB/s, so the SIMD scan is not the dominant cost.

### SIMD bandwidth and parser state

*Recorded 2026-09-01.*

SIMD16 is the useful NEON width; SIMD32 is slower. Ideal load bounds (51–102 GB/s) are not parser
ceilings, because string, UTF-8, escape, depth, number and event state must carry across
vectors. The structural-bitmap path lost to the direct run on token-dense JSON.

### Comparator context

*Recorded 2026-09-01.*

For order of magnitude only: yyjson (DOM, A14) runs ~2.4–3.5 GB/s on Twitter, simdjson ~2.2 and
sajson ~1.7, roughly 0.85–1.8 cycles/byte under different API contracts. simdjson's paper reports
Stage 1 at 0.5–1 cycles/byte.

Sources: [yyjson performance table](https://github.com/ibireme/yyjson#performance), [yyjson benchmark corpus and methodology](https://github.com/ibireme/yyjson_benchmark), [simdjson paper](https://arxiv.org/abs/1902.08318), [simdjson performance notes](https://github.com/simdjson/simdjson/blob/master/doc/performance.md), [sajson design notes](https://github.com/chadaustin/sajson), and [Apple's M1 Pro specification](https://support.apple.com/en-us/111902).

### Theoretical planning ceilings

*Recorded 2026-09-01.*

| Boundary | Current representative range | Plausible planning ceiling | Ceiling at 3.2 GHz |
| --- | ---: | ---: | ---: |
| Raw parser → `StreamParseSink` | 866–1,515 MB/s, 2.11–3.70 c/B | 3,000–4,000 MB/s | 1.07–0.80 c/B |
| Typed parser → `PartialSink` materialization | 351–847 MB/s, 3.78–9.12 c/B | 1,500–2,000 MB/s | 2.13–1.60 c/B |

Planning targets are ~3,500 MB/s raw and ~1,800 MB/s typed. The raw target assumes near
one-pass scanning with cheap record writes; the typed target assumes schema-specialised direct
routes.

### Data shape is a first-order term

*Recorded 2026-09-01.*

| Shape | Effect on the ceiling |
| --- | --- |
| Long ASCII strings | SIMD scanning dominates; the current scanner reaches about 13 GB/s, so this shape is not representative of mixed-parser throughput. |
| Token-dense objects/arrays and small integers | Structural dispatch, event records, key routing, and branch density dominate. A structural bitmap is not automatically beneficial. |
| Canada's float-heavy geometry | Number conversion and typed writes expose the semantic floor: roughly 866 MB/s raw and 351 MB/s typed today. |
| Escaped Twitter and long escaped text | Escape decoding, Unicode validation, and emitted-byte handling lower both boundaries; typed storage adds another copy/assembly cost. |
| CITM's high whitespace fraction and deep/repeated keys | Whitespace scanning is cheap when the fast path applies, but depth, key matching, and repeated routing still exercise the control plane. |
| Small chunks or one-byte feeds | Per-call state preservation and sink checks dominate. This is a latency contract, not a realistic bulk ceiling. |

Typed throughput cannot be derived from raw by a fixed multiplier, because materialization
writes and allocates per shape.

### Biggest architectural limiter

*Recorded 2026-09-01.*

The largest gap is that every token is interpreted twice: the parser encodes a
`StreamEventRecord` and `PartialSink.events` decodes and routes it. The proposed next step is an
optional schema-specialised fused typed path that bypasses `StreamEventBatch` for known schemas,
without generating one parser per model. It should be measured against the same payloads,
including assembly and i-cache behavior.

### Interpretation and measurement caveats

*Recorded 2026-09-01.*

Cycle figures are normalized estimates, not counter measurements. Comparators run on other CPUs
and APIs. Typed rows omit per-chunk snapshots.

## The fused slice, retired — and where the object-heavy gap actually is

*Recorded 2026-09-01.*

`FusedParseExperiment.swift`, its tests and its benchmark rows are deleted. Its findings had
shipped in the fusion series, and it cost 615 lines of cloned code in the shipping module. Its
control shapes survive as `TypedShapeBenchmarks.swift`. Final reading:

| payload | raw counting | typed (production) | slice | slice lead |
|---|---:|---:|---:|---:|
| double array, 40 K | 514 us | 924 us | 761 us | +21.4% |
| int fields, 64 K members | 1166 us | 1849 us | 1471 us | +25.7% |
| int fields, no key matches | 1166 us | 2013 us | 1352 us | +48.9% |
| nested miss subtrees | 858 us | **991 us** | 1237 us | −19.9% |

The slice still leads on the three routing shapes and trails on skipped subtrees, because it
ignores dispositions.

### The key match is not the object-heavy bottleneck

*Recorded 2026-09-01.*

Three measurements say a better matcher will not help. The 48-member indexed table is flat
across first member, last member and miss (26–27 us). Dictionary lookups are ~21–23 ns, about
0.7% of GSoC. The NEON block match and the predictor both lost already. A macro-emitted LUT
would only remove one-time setup. The one untested option is a SwissTable-style byte-tag vector,
which would have to replace the scan, never precede it.

### Where it is instead: what happens after the key resolves

*Recorded 2026-09-01.*

Corpus raw against typed, p0 MB/s, same run:

| payload | raw | typed | typed/raw | typed mallocs |
|---|---:|---:|---:|---:|
| Qwen 3 search tool call | 1355 | 225 | 0.17 | 7 |
| GSoC 2018 (`StreamDictionary`) | 4184 | 895 | 0.21 | 11 K |
| LLM message | 3860 | 1152 | 0.30 | 2,913 |
| Twitter full (26-field model) | 1841 | 576 | 0.31 | 1,078 |
| CITM catalog | 2176 | 944 | 0.43 | 2,280 |
| Canada | 1050 | 543 | 0.52 | 2,658 |
| Mesh | 820 | 478 | 0.58 | 2,230 |
| Twitter escaped | 1324 | 918 | 0.69 | 109 |
| **Twitter (3-field model)** | 1841 | **1566** | **0.85** | 114 |

The same Twitter payload runs at 0.85 of raw with a 3-field model and 0.31 with a 26-field one:
what gets stored matters, not what gets matched. Capacity hints price the allocation half (LLM
+27%, GSoC +16%), so unhinted allocation is the larger lever. The Qwen rows are fixed-cost bound
and read separately.
## The allocation the census found: `StreamString`'s bookkeeping, not its blocks

*Recorded 2026-09-01.*

The capacity-hint variants of the object-heavy typed models bought +16% (GSoC) and +27% (LLM
message) by halving the malloc count. The hypothesis was the block schedule's doubling ramp; a
census showed it was wrong.

### The census

*Recorded 2026-09-01.*

`StringSizeCensus.swift` (`STREAM_PARSING_STRING_CENSUS=1`) replays the block schedule over the
string lengths a real parse produced.

| payload | values | inline | promoted | block buffers, fragment-fed → hinted | blocks-array allocs, today → reserved |
|---|---:|---:|---:|---|---|
| GSoC 2018 | 10,112 | 5,605 | 4,507 | 6,779 → 6,197 | 2,272 → 1,690 |
| LLM message | 1,276 | 730 | 546 | 1,494 → 1,092 | 948 → 546 |
| Twitter full | 811 | 540 | 271 | 271 → 271 | 0 → 0 |

`StreamString` is 82–84% of the typed layer's allocations on GSoC and LLM; Twitter is the control
and confirms the 512-byte start. Perfect size knowledge saves only 582 (GSoC) and 402 (LLM) block
buffers. The larger costs were bookkeeping: the `blocks` array doubling (25% of GSoC's
`StreamString` mallocs, 39% of LLM's), and a fragment-fed value re-reserving only the fragment in
hand after every sealed block.

### The change

*Recorded 2026-09-01.*

Both fixes are local to `appendBlocked`: reserve the whole block once a block has sealed (read from
`storageBits`, no dependent load), and reserve `blocks` to four at the first seal, keyed on
`capacity == 0` so a hinted reserve is not reallocated.

### Measured (3 clean interleaved rounds, best-of-3 p0 / median p50)

*Recorded 2026-09-01.*

| row | Δp0 | Δp50 | mallocs |
|---|---:|---:|---|
| Real LLM message - bulk discarding | **+11.2%** | +11.4% | 2,913 → 2,069 (−29%) |
| Real GSoC 2018 - bulk discarding | **+5.5%** | +5.6% | 11,000 → 9,518 (−13%) |
| Real LLM message string capacity hint | +1.2% | +2.7% | 1,415 → 1,313 (−7%) |
| CITM / Mesh / Canada / Twitter / GitHub / Twitter full | −0.4..+0.9% | | unchanged |
| Real GSoC string capacity hint | −0.1% | +0.7% | 7,511 → 7,387 (−2%) |
| Real Qwen 3 search - bulk discarding | −1.7% | −1.6% | 7 → 7 — the documented bimodal row |

Byte-fed and streaming rows are flat (within ±1%). `PartialSink.stringChunk` is byte-identical;
the change sits entirely in the out-of-line `appendBlocked`, which runs once per sealed block.

### What this leaves

*Recorded 2026-09-01.*

Hinted rows still lead (GSoC 1,045 vs 946, LLM 1,489 vs 1,290), but size knowledge is now worth
about half what it was. The larger remaining term is the per-fragment append itself.

## The open element moves into the storage

*Recorded 2026-09-08.*

> **Correction.** The frozen-tail chain under *Snapshots after the move* (`previous`/`previousTotal`
> links, compaction, the `spare` block) is not what shipped: the open element lives inline in
> `StreamArray.pending`, so a plain value copy is the snapshot. See "Correction: the frozen-tail
> chain is not what shipped" under "Design notes relocated from source comments".

A profile of the Twitter full typed parse showed where the typed rows' missing two-thirds went:

| where | share of wall |
|---|---:|
| `memmove` and struct copy/destroy witnesses | ~39% |
| parser (structural run, numbers, strings, UTF-8) | ~32% |
| every `PartialSink` method together | ~8% |
| malloc/free | ~3.5% |
| long-key tail compare | ~2.6% |

The `memmove`s came from `_streamArraySchema`'s element open moving an 11,904-byte
`BenchmarkTweetFull.Partial` about six times per tweet. The sink's 8% was too small a ceiling for a
generated per-type sink, so this change went after the moves instead.

### The protocol

*Recorded 2026-09-08.*

The element is copy-initialised in place from a template at the end of the tail block, and the sink
writes through that slot's address. The tail became a `StreamBlock` (`ManagedBuffer`, one
allocation per block, non-generic header), the template became a leaked per-schema pointer rather
than a closure, and uniqueness is settled once per container (`prepareWrites`,
`PartialSink.reseat()`) rather than per element, which had cost the double array 29%. The
dictionary's values took the same shape.

### Snapshots after the move

*Recorded 2026-09-08.*

Copying the tail on write cost `Retention 100 users` 90%, and freezing it into the spine made
`Retention Mesh - window 16` quadratic. The form described here froze a shared tail in place,
chained it behind a fresh tail, compacted the chain, and reused a `spare` block. Feeding chunks to
the three-field Twitter model with the latest state held:

| chunk | before | after |
|---|---:|---:|
| 64 B | 319 MB/s | 268 MB/s |
| 16 B | 132 MB/s | 98 MB/s |
| 4 B | 41 MB/s | 28 MB/s |

A retained snapshot inside an open element costs a fixed ~40 ns per cycle; non-retained snapshots
and view reads gained.

### Measured (3 interleaved rounds against 7229235, best-of-3 p0 / median p50)

*Recorded 2026-09-08.*

Typed corpus rows (raw controls within ±2%):

| row | base p0 | cand p0 | Δp0 | Δp50 | mallocs |
|---|---:|---:|---:|---:|---|
| Real Twitter full - bulk discarding | 576 | 791 | **+37.3%** | +37.1% | 1,078 → 1,266 |
| Real GitHub events - bulk discarding | 844 | 1052 | **+24.6%** | +25.3% | 63 → 80 |
| Real GSoC 2018 - bulk discarding | 943 | 1099 | **+16.5%** | +17.1% | 9,519 → 9,676 |
| Real Qwen 3 structured response - bulk discarding | 400 | 437 | +9.3% | +10.4% | 81 → 81 |
| Real Mesh - bulk discarding | 481 | 525 | +9.1% | +9.0% | 2,231 → 2,233 |
| Typed shape synthetic double array - typed parse | 752 | 817 | +8.6% | +7.9% | 1,264 → 1,264 |
| Real Qwen 3 workspace edit tool call - bulk discarding | 528 | 557 | +5.5% | +6.5% | 105 → 107 |
| Real Canada - bulk discarding | 543 | 565 | +4.1% | +3.8% | 2,659 → 2,671 |
| Real LLM message - bulk discarding | 1286 | 1306 | +1.6% | +1.5% | 2,069 → 2,069 |
| Real Twitter - bulk discarding | 1584 | 1592 | +0.5% | +0.2% | 114 → 114 |
| Real CITM catalog - bulk discarding | 943 | 927 | -1.7% | -0.8% | 2,281 → 2,403 |

The gain tracks the partial's size: the full Twitter element shrank from 11,904 to 6,608 bytes and
gained a third, while the 289-byte model is flat. CITM's cost is dictionary machinery.

Streaming and snapshots:

| row | Δp0 | Δp50 |
|---|---:|---:|
| Stream Array of structs - snapshot per byte | +331% | +332% |
| Scaling 400 users - snapshot per byte | +333% | +331% |
| Stream Array of structs - snapshot per 64B chunk | +30% | +30% |
| API PartialsStream Qwen 3 structured response - snapshot per 64B chunk | +38% | +38% |
| API PartialsStream Qwen 3 workspace edit - snapshot per 64B chunk | +23% | +23% |
| Stream Array of structs - view read per byte | +4% | +4% |
| Real * - byte by byte discarding | -2..+7% | |
| Retention 100 users - window 4 / 16 / 64 | -59% | -59% |
| Retention 100 users - keep all | -71% | -72% |
| Dictionary 8..512 keys - snapshot per byte / window 16 | -58..-72% | |
| Retention Mesh - window 16 | -21% | -21% |

A snapshot is now a retain, hence the +330% per-byte rows; rows that keep every snapshot pay an
allocation and reseat per cycle.

## One parse path: windowed mode removed, number extents from the block masks

*Recorded 2026-09-21.*

Two changes, 2026-09-20/21, measured separately with interleaved prebuilt binaries under heavy
machine load (floor about ±1.5% on p0).

### Windowed mode is gone

*Recorded 2026-09-21.*

Windowed mode (`JSONParserWindow.swift`, `JSONParserShapes.swift`, the C window indexer, the
long-decimal kernel and `windowThreshold`) was deleted, about 2,300 lines; it was off by default and
won only Canada and Mesh while losing 17–30% on typed string-heavy rows. `dispatchOnce` and the
block walk's re-probe hook (`blockWalkProbeThreshold`, `parseProbing`) survived, leaving `parse` and
`consumeStructuralRun` opcode-identical.

**`JSONParser`'s size is a placement lottery, not a cache-line effect -- measured, after a false
start.** Shrinking the parser from 96 to 80 bytes first read as a ~3–4% typed loss under load; a
clean sweep over seven padded sizes showed otherwise:

| row | 80 | 88 | 96 | 96 again | 104 | 112 | 128 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Dictionary 128 keys - discarding | -0.8% | -0.8% | 0 | 0.0% | 0.0% | -0.7% | +0.1% |
| GitHub events - bulk discarding | +0.2% | -0.1% | 0 | +0.2% | +0.2% | -0.7% | -2.9% |
| Twitter - bulk discarding | +0.3% | +0.2% | 0 | +0.1% | +0.4% | -1.3% | -2.2% |
| Twitter full - bulk discarding | +0.2% | -1.0% | 0 | +0.3% | +0.7% | -0.8% | -3.0% |
| Twitter full - 16KB chunks discarding | -0.4% | -1.3% | 0 | -0.2% | +0.3% | -1.3% | -3.1% |
| Canada - bulk discarding | -1.1% | +0.1% | 0 | +0.1% | +0.1% | -0.4% | -0.1% |
| Retention 100 users - window 16 | -0.3% | 0.0% | 0 | 0.0% | -0.1% | -0.3% | -4.0% |
| Twitter - bulk (raw) | -0.5% | -0.2% | 0 | -0.2% | -0.4% | -0.4% | -0.1% |
| mean of 11 rows | -0.20% | -0.22% | 0 | +0.09% | +0.25% | -0.69% | -1.77% |

80 vs 96 is −0.2%, so the padding was removed; 128 bytes is the worst point. The response is
neither monotone nor 64-periodic, which points to sink placement. A change that grows `JSONParser`
past ~104 bytes must be swept, not A/B'd once.

**The aligned box: built, measured, rejected.** `PartialsStream` as a handle over one
line-aligned allocation of parser, sink and value, with hot code opcode-identical:

| | box, 16-aligned | box, 64-aligned |
| --- | ---: | ---: |
| Twitter bulk / 16 KB | -1.0 / -1.1% | -0.9 / -1.2% |
| GitHub / LLM / GSoC | -0.7 / -0.7 / -0.6% | -0.7 / -0.8 / -0.5% |
| Canada / Mesh | +0.4 / +0.3% | +0.4 / +0.3% |
| Twitter escaped byte by byte | 0.0% | 0.0% |
| mean of 20 | -0.10% | -0.28% |

64- and 16-alignment are indistinguishable, and the box costs string and object rows about a point,
so it was not kept (patch at `~/.cache/sspab/s13/aligned_box.patch`).

### Number extents from the block masks

*Recorded 2026-09-21.*

The classifier now emits a `scalar_end` mask (whitespace, `,` and brackets), so the walk reads a
number's end with a shift, AND and bit count instead of running `streamNumberRunEnd` per token.
Error parity holds by construction: a longer extent means a malformed token, `emitNumber` fails it
with `.invalidNumber`, and the walk hands it back to the scalar loop, which reports the same error.
As shipped (gate unchanged) the mean was +0.3%, all within the floor.

With the gate forced open, mask extents vs the scan:

| row | raw | typed |
| --- | ---: | ---: |
| Mesh | +20.4% | +12.7% |
| Canada | +3.9% | +8.3% |
| Numbers small integers | +31.9% | -- |
| Numbers large integers | +10.6% | +3.1% |
| Numbers floats | +8.4% | +2.6% |
| Qwen 3 workspace edit | +5.0% | +0.9% |
| Twitter / GitHub / CITM | +2.0 / +2.2 / +0.9% | +0.7 / +0.4 / +0.3% |
| GSoC / LLM | -0.2 / -0.2% | -0.6 / 0.0% |

The ungated walk against the shipped gated parser still loses, so the gate stays:

| row | raw | typed |
| --- | ---: | ---: |
| Canada | -5.1% | -8.5% |
| Mesh | -7.4% | -11.6% |
| Qwen 3 workspace edit | -27.6% | -2.1% |
| Qwen 3 structured response | -11.6% | -0.6% |
| LLM message | -2.1% | -2.6% |
| Twitter escaped | -3.7% | -1.9% |
| Numbers wide exponent floats / large integers | -28% / -25% | -15% / -9% |
| Twitter / CITM / GitHub / GSoC | within +-1% | within +-1% |

Mesh's walk penalty fell from −26.4% to −7.4%. The entry condition that later landed is in "When
the walk runs: a signal in the ladder, a verdict per block"; a `Twitter spaced` corpus was added for
it.

## Separators after the token: number arrays and the key's colon

*Recorded 2026-09-28.*

Three changes, 2026-09-22..28 (`1f92f5b`, `289c859`, `bda6aeb`), each taking a separator together
with the token before it so neither the ladder nor the block walk makes a trip for a byte that emits
nothing. A/Bs use `-align-all-functions=6` builds and the median of five interleaved rounds.
Minified, spaced and indented separator rows were added (`SeparatorShapeBenchmarks.swift`).

### Landed: `fuseNumberRun`, an array's numbers taken without the ladder

*Recorded 2026-09-28.*

`fuseNumberRun` takes an array's comma, one optional space and the next number in a loop, falling
back to the ladder for anything else; events and errors are unchanged. Placement decided the result:

| | inline in the number arm | `@inline(never)`, entered at an array's comma |
| --- | ---: | ---: |
| Mesh typed | +25.6% | +22.7% |
| Mesh raw | | +19.9% |
| Mesh dynamic | | +16.9% |
| Canada typed | +0.7% | +2.2% |
| Twitter escaped typed | -1.6% | >= -0.4% |
| LLM raw | -1.8% | |
| byte-fed number rows | -1.6..-3.0% | about 0 |
| GSoC / Twitter escaped raw | | -2.0% / -1.1% |

The inline loop changed register allocation for every ladder path, so it went out of line behind a
cheap guard, which became the default rule for new structural-run fast paths.

### Landed: the key's colon, taken with the key in the block walk

*Recorded 2026-09-28.*

An in-block key now checks the byte after its closing quote and, if it is `:`, moves straight to
`.value`, saving a mask-loop iteration. Typed: Twitter +5.9%, Twitter spaced +6.3%, CITM +4.5%,
Twitter full +3.3%, GitHub +2.8%, GSoC +2.0%, no typed row below −0.3%; raw indented keyless rows
−1.9..−4.1%.

### Rejected: the value's comma, taken with the value in the block walk

*Recorded 2026-09-28.*

Testing for `,` after each value in the walk gave a +0.5% typed mean (CITM +1.0%, literals indented
−1.2%) for seven copies of the tail (1,344 → 1,760 instructions); the binary cost was judged larger
than the gain. Patch at `~/.cache/sspab/s13/rejected_comma.patch`.

### Landed: indented number arrays leave the walk for `fuseNumberRun`, with a predicted indent

*Recorded 2026-09-28.*

The walk spent ~275 instructions per number in an indented array against `fuseNumberRun`'s 196. The
walk's number arm now hands an array's comma to `fuseNumberRun`, which takes a whole whitespace run
using a predicted indent (`numberRunIndent`, a parser field at padding offset 9) checked by a
predicted branch; counting the indent directly put a load on the scan's critical path. Against
`289c859`:

| row | raw | typed |
| --- | ---: | ---: |
| Separators numbers indented | +45.3% | +36.7% |
| Separators number pairs indented | +6.3% | -1.1% |
| Separators literals indented | +5.9% | +1.9% |
| GSoC | +3.1% | |
| other typed rows | | within -1.5% |

−1.5% is the layout floor on these builds; the ladder is byte-identical.

### Measured: the whole series against where it started

*Recorded 2026-09-28.*

The branch (`t3code/unify-parser-path`, from `c89324a`) was fast-forwarded onto `new-architecture`
at `d8da86d`; upstream's own commits measured flat over the period.

| row | raw | typed |
| --- | ---: | ---: |
| Mesh | +14.0% | +12.3% |
| LLM message | | +6.7% |
| GitHub events | +6.9% | |
| Twitter | +6.6% | +2.1% |
| GSoC 2018 | +5.9% | +2.3% |
| Canada | +5.4% | -0.7% |
| CITM catalog | +5.2% | +0.9% |
| Twitter escaped | -5.8% | +1.7% |
| Qwen search | | -4.6% |
| Separators numbers indented | | +47.5% |
| Separators literals spaced | -21.8% | -6.2% |
| Separators literals minified | -7.7% | |
| Separators records minified | -4.9% | |
| Separators strings minified | | -4.8% |

The separator-row losses are not attributed; the suspects are the stateless signal (`515429e`) and
the escape staging (`06dc4a3`).

## Design notes relocated from source comments

*Recorded 2026-09-15.*

Rationale moved out of source comments, each site keeping a one-line pointer to its section here.
Numbers are arm64 (M1 Pro) unless stated.

### Raw parser (`JSONParser*.swift`)

*Recorded 2026-09-15.*

#### The structural block walk

*Recorded 2026-09-15.*

`JSONParserBlocks.swift` walks 64-byte blocks driven by masks from
`stream_parsing_classify_structural_block`, replacing the whitespace, string and number scans and
the per-string non-ASCII reduction; every arm restates `consumeStructural` and hands anything
unsettled back to the scalar loop. The grid re-anchors at each token's end, so carries are always
zero; the anchored alternative took GSoC/LLM from +15%/−3% to −9%/−20%. The walk is `@inline(never)`
so its hoisted constants stay out of `consumeStructuralRun`'s prologue.

#### When the walk runs: a signal in the ladder, a verdict per block

*Recorded 2026-09-21.*

The walk is entered when the ladder sees whitespace followed by whitespace or a quote, and left on a
block the classifier marks `ladder_block`; both tests depend only on the bytes at the cursor. The
census of whitespace runs that fixed the rule:

| corpus | runs | one byte | two or more |
| --- | ---: | ---: | ---: |
| CITM catalog | 76,337 | 33.9% | 66.1% |
| Twitter | 28,826 | 46.3% | 53.7% |
| GitHub events | 2,526 | 45.2% | 54.8% |
| GSoC 2018 | 41,713 | 45.5% | 54.5% |
| Twitter spaced | (Python `json.dumps`) | 100% | 0% |
| Mesh | 73,024 | 100% | 0% |
| Canada / LLM / Twitter escaped / Qwen | <= 18 | -- | -- |

Against the previous strike-count gate:

| row | raw | typed |
| --- | ---: | ---: |
| CITM catalog | -1.4% | +2.7% |
| Twitter full | -- | +2.5% |
| Dictionary 128 keys / Retention 100 users | -- | +2.1 / +2.0% |
| LLM message | -1.2% | +1.6% |
| GitHub events | -0.6% | +1.5% |
| GSoC 2018 | -0.6% | +1.1% |
| Qwen 3 workspace edit / structured | -0.7 / -1.6% | +1.1 / +0.3% |
| Twitter / Twitter escaped / Twitter spaced | -0.3 / -0.7 / -1.0% | +0.8 / +0.6 / +0.4% |
| byte-fed rows (6) | +0.3 .. +2.7% | |
| Canada | +1.2% | -1.4% |
| Mesh | -3.9% | **-5.5%** |
| mean of 41 rows | | +0.23% |

Mesh is the one real loss (−5.5%), from the signal's cost in the whitespace slow path. The spellings
that lost:

| spelling | what happened |
| --- | --- |
| signal on any whitespace byte; walk left only on a whitespace-free block | Mesh -7.0% raw / -10.6%: it enters on `, ` and stays |
| signal as `return ~i` to an outer driver loop that calls the walk | rows that never signal -1..-3% (Canada -1.9%, Mesh -2.9%): a second exit from the ladder's loop |
| the same signal as `i = ~i; break` | 169 stack accesses against 191, and *worse*: Canada -5.2%, Mesh -6.0% |
| two whitespace bytes only (no quote) | Twitter spaced -5.0%: Python-style objects want the walk |
| signal read off the scan's results (run >= 2, or stopped on a quote) | Mesh -3.2% but Canada raw -7.1%, Qwen raw -5.5%, `Pretty printed users - 64B` -10.6%, Qwen typed -1.6% |
| lookahead byte reused: when it is neither whitespace nor a quote it goes straight to the dispatch (`i += 1; byte = next`), skipping the scan | Mesh +3.6% (raw +2.1%), and the rest down: Twitter escaped -3.5%, Retention -2.9%, Canada -2.6%, Qwen -2.6/-2.4%, Twitter full -2.1%; raw Canada -4.5%, Qwen -5.2/-5.0% (mean -1.43%, floor -0.22%). 21 fewer instructions and 19 fewer stack accesses in the `NullSink` run; the compiler gave the shortcut its own edge into the token dispatch (and a free `next >= 0x40` tier) |
| the same, as `i += 1; continue` (no new edge into the dispatch; the byte is reloaded at the loop head) | 8 rounds, Mesh floor 0.0%: Mesh **+2.8%**, Mesh 16KB +0.7%, raw Mesh -2.4%; CITM -0.5%, Canada 0.0%; Twitter spaced -2.8% and Twitter escaped -2.4% on rows whose floor read -1.6% and -1.8% in that run. Not rejected by these numbers alone; re-tried on top of the fused signal below and closed there (Mesh -3.8%, LLM -2.5%) |

The signal was then fused into one AND and one branch (`signalBitmap` as a computed `static var`,
since a `static let` cost a lazy addressor call). `sig` is the fused test; `sigfus` adds the
`i += 1; continue` shortcut:

| row | `sig` raw / typed | `sigfus` raw / typed |
| --- | ---: | ---: |
| GSoC 2018 | +2.8 / +1.0% (16KB +0.9%) | +2.3 / +0.3% |
| CITM catalog | +2.4 / +0.7% (16KB +1.2%) | +0.8 / +1.2% |
| GitHub events | +0.6 / +0.5% | +0.5 / +0.8% |
| Twitter / spaced / full | +0.8 / +0.8 / -- ; +0.4 / +0.2 / +0.3% | +0.9 / +1.0 / -- ; +0.7 / +0.1 / +0.8% |
| Qwen 3 structured / workspace edit | 0.0 / 0.0 ; +0.7 / 0.0% | +0.8 / +1.1 ; -0.1 / -1.0% |
| LLM message | -1.3 / 0.0% (16KB +0.2%) | +1.5 / **-2.5%** (16KB -2.2%) |
| Mesh | -2.0 / -0.9% (16KB +0.5%) | +2.2 / **-3.8%** (16KB -0.6%) |
| Twitter escaped | +0.7 / -0.3% | +0.9 / -0.9% |
| Canada (24 whitespace bytes: never signals) | -1.3 / -2.6% (16KB -2.6%) | +0.1 / -4.5% |
| Retention 100 users / Dictionary 128 keys (minified: never signal) | +3.2 / +0.8% | +3.0 / +2.3% |
| mean of 34 rows | +0.22% | +0.11% |

`sig` landed; `sigfus` is closed (LLM typed −2.5%, Mesh typed −3.8%).

#### Staging the escaped string tail: the scan's load is the copy

*Recorded 2026-09-21.*

Typed `LLM message` is an escape-cycle benchmark (median 14-byte runs between escapes), and
`coalescedEscapedStringTail` scanned each run and then copied it. `streamStringRunStaging` stores each
scanned 16-byte block into the coalescing buffer as it scans, so the copy is the scan's load. Only
the tail changed (719 → 594 instructions for `PartialSink`):

| row | raw (`- bulk`) | typed (`- bulk discarding`) |
| --- | ---: | ---: |
| LLM message | +5.7% | +5.8% (16KB +5.9%) |
| Twitter escaped | -3.2% | +1.3% (16KB +1.3%) |
| GSoC | +0.9% | +1.5% |
| Twitter | +0.5% | +1.0% |
| CITM | +0.9% | -1.1% |
| GitHub | -0.5% | -0.3% |
| Qwen structured | 0.0% | -1.5% |
| Twitter full | | -0.2% |
| Dictionary 128 keys | | -1.7% |
| Retention 100 users | | -3.1% |

Retention and Dictionary never reach the tail; their losses are layout from the tail's smaller size.

#### Lending `StreamString`'s tail to the scan (built, measured, rejected)

*Recorded 2026-09-22.*

A sink requirement (`stringStorage()`, `lendsStringStorage`) let `PartialSink` lend the
`StreamString` tail so staging stored straight into it, removing the flush copy. Fixing three codegen
traps on the way (bridgeable `[StreamBlock<UInt8>]`, `blocks = []` allocating, and an `init()` that
assigns fields in its body costing two retain/release pairs per value) brought it from −5.6% to the
final shape:

| row | raw (`- bulk`) | typed (`- bulk discarding`) |
| --- | ---: | ---: |
| GSoC | -2.0% | +4.1% (16KB +4.1%) |
| LLM message | -0.2% | -1.4% (16KB -1.0%) |
| Twitter | +0.1% | -1.7% (16KB -1.5%) |
| Twitter escaped | -0.4% | -0.5% (byte-fed -1.9%) |
| GitHub | | -1.1% |
| Twitter spaced | | -0.9% |
| Canada | | -0.6% (16KB -0.6%) |
| Qwen workspace / structured | | -0.6% / -0.2% |
| Retention 100 users | | +5.8% |
| **mean** | | **-0.04%** |

Rejected for a −0.04% mean: a lend pays only for strings longer than the parser's buffer, and LLM's
early promotion costs more than the one copy it avoids. Patch at `~/.cache/sspab/s13/rejected_lend/`.

#### Skipping a subtree inside the block walk (built, measured, rejected)

*Recorded 2026-09-15.*

Doing a `.skip` in place inside the block walk won on small subtrees (Twitter +3.5%, GitHub +3.1%)
but lost on large ones (CITM −3.7%, LLM −1.4%), because subtrees outliving the block are re-read; the
sweep mean was +4.07% against +5.24%, so it was not kept.

#### The skip block scanner

*Recorded 2026-09-15.*

`JSONParserSkip.swift` scans a skipped subtree 64 bytes at a time (`stream_parsing_classify_skip_block`),
visiting only brackets outside strings and delivering only the matching close. The block loop is out
of line because inlining its hoisted constants into `consumeSkipRun` cost byte-fed Twitter escaped
−5.1%; UTF-8 validation is deferred to the first all-ASCII block, and bracket kinds are read from the
byte rather than from extra masks.

#### Two copies of the structural run, and why the body must be `@_transparent`

*Recorded 2026-09-15.*

`structuralRun(blocks:)` is instantiated twice with a literal flag, because sharing one loop cost the
ladder registers (Mesh −7.3%, Canada −4.0%). The shared body must be `@_transparent`:
`@inline(__always)` cost Mesh 4.0% and `@inlinable` 7.4%, while `@_transparent` measured +0.00%. On
x86 the block copy is a call, since inlining both cost Mesh −7.8%.

#### Reading an escaped string value inside the structural run

*Recorded 2026-09-15.*

`consumeEscapedStringInRun` finishes an escaped string value inside the run instead of handing it
back for a rescan. It must not fuse the following comma, because `self.depth`/`self.containers` are
stale inside the run; zeroing `self.depth` makes the fusion decline, which cost less than either
storing the run's registers first or threading a `fusing` flag (byte-fed LLM −5%).

#### The escape scratch: a reserved region, not a stack local

*Recorded 2026-09-15.*

Eight bytes reserved past `bufferCapacity` give a decoded escape a stable in-memory address; a
`withUnsafeBytes` local instead cost −10..−14% on escape rows. The whole word is stored
unconditionally: a per-byte loop turned Twitter escaped from +4.3% to −2.2%.

#### Coalescing escaped string content

*Recorded 2026-09-15.*

From the first backslash, `coalescedEscapedStringTail` copies content into the parser's buffer and
hands it over per buffer-full (LLM chunks 26,076 → 2,003). Every sink takes this path, accepting
~11% on a counting sink over a second delivery mode. The tail is `@inline(never)` (inline cost raw
LLM −52%), the coalescing flag is a compile-time literal, and both buffer appends are wide bounded
stores.

#### `parse(byte:)`'s one-shape fast path

*Recorded 2026-09-15.*

`parse(byte:)` drives `dispatchOnce` directly and checks first for an ordinary ASCII byte inside a
string value, delivering it with one `stringChunk` call. The condition order (state, then byte range)
was measured; `deliverStringByte` is `@inline(never)`.

#### `trimmingIncompleteUTF8` must be forced inline

*Recorded 2026-09-15.*

Left to the optimizer it stopped being inlined into the byte-fed `consumeStringRun<PartialSink>`
copy and cost byte-fed LLM 1.4%; forcing it restores the previous code.

#### `sequenceLength`: counted, not branched, and not a nibble table

*Recorded 2026-09-15.*

A UTF-8 lead's length is counted as three independent compares plus one. A packed nibble table lost
2–4% across the corpus from its 10-byte immediate inlining into `parse`; the counting form gained
Twitter +1.4%, Twitter escaped +2.0%, LLM +1.8%, at Canada −3.7% (layout).

#### `JSONParser`'s field order is a cache-line decision

*Recorded 2026-09-15.*

Everything a parse touches lives in the first 64 bytes, with small fields narrowed rather than
bit-packed. New one-byte fields go in the padding at offset 9; anywhere earlier turned every
`consumeStructuralRun` specialisation's `strh` into `sturh`.

### Scanners and C shims (`StreamScanners.swift`, `StreamParsingShims`)

*Recorded 2026-09-15.*

#### The structural block classifier's two-table encoding

*Recorded 2026-09-15.*

A byte's classes are `lo_table[b & 0xF] & hi_table[b >> 4]`; the eight class bits were rearranged to
free room, and whitespace takes a separate low-nibble lookup. Measured on Twitter: this spelling 9.43
ns/block, `(c & 0x01) | (v == 0x20)` 9.87, compare-derived operators 10.53.

#### `find_escaped` stays scalar

*Recorded 2026-09-15.*

The escape finder's `bs_bits + starts` carry chain has no NEON equivalent (no segmented scan) and runs
on idle integer ports. Two NEON forms measured +7..+31% slower per block, and a `bs_bits == 0`
early-out +0.7..+17.6% slower.

#### The x86 escalation bound in `streamStringRun`

*Recorded 2026-09-15.*

On x86-64 the scanner runs two SIMD16 blocks inline before escalating to `streamStringRunWide`, with
the limit folded into the loop bound (`narrowLimit`). A per-iteration counter cost CITM −2.6% and Qwen
search −5.0%; gating on `streamHasAVX2` inline cost CITM −9.9%, so the check stays behind
`@inline(never)`.

#### The first-hit lane: a branchless combination, because x86 un-does `cmov`

*Recorded 2026-09-15.*

`streamFirstHitLane` reads the mask as two 64-bit words and takes trailing zeros over eight, replacing
a sixteen-way branch ladder. The halves are combined arithmetically, because x86's cmov converter
turned a ternary back into branches:

| | lane |
| --- | --- |
| low has a hit | `lowCount / 8` (0 ... 7, mask is 0) |
| low is empty | `8 + highCount / 8` (8 ... 16, mask is all ones) |

#### `streamHashBytes`: FNV's shape, not its arithmetic

*Recorded 2026-09-15.*

The key hash keeps FNV's form but feeds two accumulators from one SIMD16 load, halving the multiply
dependency chain; keys under sixteen bytes take a bounded word ladder.

### Typed layer (`PartialSink`, schemas, sinks, conversions)

*Recorded 2026-09-15.*

#### `PartialSink`'s frame stack: a fixed allocation, two slots of headroom, and the overflow frame

*Recorded 2026-09-15.*

The frame stack is one allocation of `JSONParser.maximumDepth + 2` frames, avoiding `Array`'s
uniqueness and bounds checks. `pushOverflowFrame` keeps overflow balanced by pushing one ignored frame
for the first over-deep container and counting the rest; the first version left the top frame on the
parent.

#### The SIMD lane store bypasses the known-slot resolution

*Recorded 2026-09-15.*

`PartialSink.storeSIMDDoubleLane` stores a `SIMD2/3/4<Double>` lane directly, since every fact
`knownScalarSlot` resolves is constant for those routes. `storeNumber` stays `@inline(__always)`
(outlined, it cost the lane path 3%).

#### Three `init(exactly:)` calls, and what they actually lowered to

*Recorded 2026-09-15.*

The generic float conversion's cost was three `init(exactly:)` calls, not genericity; replacing them
(with `Self(_:)`, `streamMaxExactPow10`, and nothing) made the `Double` specialisation straight-line,
so the non-generic `Double` body was deleted and `Float` gained the same three tiers.

#### `streamEiselLemireAny`: a guarded bridge, not `.map`

*Recorded 2026-09-15.*

Superseded by `StreamFastFloatConvertible` ("Extensible fast decimal conversion"). The bridge used
foldable type tests and `guard let`, because `.map` formed a real closure in the unspecialised generic.

#### Initial-value templates for generic containers, and when a hoist pays

*Recorded 2026-09-15.*

Generic containers cannot hold a stored static template, so each open paid a generic-metadata lookup.
7a21472 hoisted the optional-container template into the schema builder (CITM discarding +39.6%);
05bace4 did the same for container builders, where a blanket hoist split by element type:

| blanket hoist | Δ |
| --- | ---: |
| Canada capacity hint / dynamic coordinates - discarding | +20..27% wall |
| Mesh capacity hint / dynamic influences - discarding | +9.7..12.2% |
| CITM catalog, Twitter full - discarding | **-5.4..-7.8%** |
| `Schema 48 members` first/last/undeclared | **-18..-22%** |

A hoist must pay for the closure context it creates, so builders choose per element type (initially
on `_streamInitialValueIsExpensive`). The template is owned through `_streamOwnedTemplate` rather
than leaked.

#### `StreamEventBatchingSink`: the third looser contract, and the flush's borrow discipline

*Recorded 2026-09-15.*

> **Removed.** `StreamEventBatchingSink` was deleted in "Landed: the event batching adapter is
> removed". This section is history.

A deferred rejection reports the token current at the flush, `StreamEventRecord.end` is unpopulated,
and skipped subtrees are delivered in full. `flush` calls the consumer outside every array borrow,
holding the arrays with `withExtendedLifetime`, so a re-entrant consumer cannot mutate a live batch.

### Streaming collections (`StreamArray`, `StreamDictionary`, `StreamString`, `StreamBlock`)

*Recorded 2026-09-15.*

#### Correction: the frozen-tail chain is not what shipped

*Recorded 2026-09-15.*

The freeze/compact/`spare` chain in "The open element moves into the storage" is not in the code;
`StreamBlockHeader` has only `count` and `capacity`. The open element is held inline in
`StreamArray.pending`, so a value copy is a snapshot, at the cost of one element move per element.
The section's other three properties still hold.

#### Landed: ordinary copy-on-write on the tail

*Recorded 2026-09-19.*

Sharing a tail block on a written-past rule was unsound once a value had two copies (`var b = a`
appends collided). `nextSlot` now calls `ensureUniqueTail`; regression tests and a Thread Sanitizer
harness pass. Measured on x86_64 Linux:

| Benchmark | Before µs | CoW µs | Change | Mallocs |
| --- | ---: | ---: | ---: | ---: |
| Real Canada — bulk discarding | 6,021.12 | 6,901.76 | -12.8% | 1,398 → 1,398 |
| Real Mesh — bulk discarding | 2,263.04 | 2,527.23 | -10.5% | 352 → 352 |
| Dictionary 512 keys — discarding | 225.15 | 248.45 | -9.4% | 39 → 39 |
| Dictionary 128 keys — discarding | 56.35 | 62.11 | -9.3% | 33 → 33 |
| Retention 100 users — keep all | 410.88 | 478.72 | -14.2% | 28 → 122 |
| Retention Mesh — window 16 | 153,000 | 161,000 | -5.0% | 603 → ≈70,000 |
| Stream Array of structs — snapshot per byte | 408.83 | 411.65 | -0.7% | 26 → 26 |
| Real Twitter — bulk discarding | 474.37 | 469.76 | +1.0% | 132 → 132 |
| Real GitHub events — bulk discarding | 73.41 | 71.87 | +2.1% | 80 → 80 |

Canada, Mesh and the dictionary rows pay the check and code growth alone; the retention rows also
copy a tail per retained snapshot. ARM numbers are not in yet.

#### Block teardown: `deinitialize(count:)`, not a `move()` loop

*Recorded 2026-09-15.*

`StreamBlock.deinit` is emitted once generically, so a `move()` loop memmoved every element onto the
stack (1.19 MB per Twitter full parse). It is now one `deinitialize(count:)` behind an `_isPOD`
guard; without the guard the double array lost 10%.

#### StreamArray block sizing for small trivial elements

*Recorded 2026-09-15.*

Trivial elements of at most sixteen bytes get 2 KB blocks (`blockByteShift`) instead of 32 elements,
since `prepareSlot` was 4.0% of typed Mesh and 3.0% of Canada. A 64-byte ceiling cost CITM 1.2% for no
gain.

#### `_appendClosed`: the whole-value route skips the open element

*Recorded 2026-09-15.*

Whole-token routes commit straight into the block slot, skipping `pending`'s move and tag writes.
`appendSealed` is `@inline(__always)` here, since outlined it was slower than the `_openElement` round
trip.

#### `StreamArray.streamSchema` must be `@inlinable`, and cached

*Recorded 2026-09-15.*

`@inlinable` lets a container-rooted parse specialise its schema closures in the client module
(unspecialised: ~2.9% in `swift_getGenericMetadata`). The schema is cached per type, now through the
public `StreamSchemaCache`; concrete `Partial`s read through a `private static let streamSchemaEntry`
because a lookup by type cost 85 ns a stream:

```
                                          static let     lookup by type     entry
Setup Flat struct - schema read (ns)        151-197          262-285        163-201
Layer Flat struct bulk - stream (MB/s)        52-56            46-49          50-55
Stream Flat struct - discarding (ns)      2845-3033        3037-3253      3043-3143
```

`StreamArray.sealedCount` is `@inlinable` so the client-specialised `drainPending` does not call the
generic getter.

#### `StreamDictionary._openValue`: three shapes, each measured

*Recorded 2026-09-15.*

Fusing `drainPending()` into the open was 32% slower on dictionary rows; folding the two overloads into
one body lost specialisation (dictionary rows −2/3, GSoC −20%). The template is `UnsafePointer<Value?>`
so the open is one `initializeWithCopy` rather than five 1 KB copies.

#### `StreamDictionary.slot` is force-inlined to avoid staging `self`

*Recorded 2026-09-15.*

Out of line, the non-mutating `slot` call made the caller copy the whole 2,164-byte dictionary twice
per key; `@inline(__always)` removes the copy.

#### `StreamString`: the first overflow append sizes the schedule from the whole byte count

*Recorded 2026-09-15.*

The first overflow append sizes the block schedule from the whole byte count in hand (a hint uses
half), so a bulk span lands in one block. Typed LLM +73.7% and GSoC +11.6% over b01cfd6, LLM mallocs
2,069 → 576, at no memory cost.

### Public API

*Recorded 2026-09-15.*

#### `PartialsStream`'s entry points must stay `@inlinable`

*Recorded 2026-09-15.*

`init(initialValue:from:)` must build the root schema in the client module (~2.9% otherwise), and
`next(_:)` must be visible so `JSONParser.parse` specialises (opaque, it was half the wall clock of
byte-fed rows and 3% of bulk).

#### Address first, view once: the Swift 6.3 PDAE crash

*Recorded 2026-09-15.*

Swift 6.3 crashes in `PredictableDeadAllocationElimination` on a generic function returning
`Optional<T.View>`. Branches yield a raw `UnsafeMutableRawPointer?` and a single exit forms the view
with `_overrideLifetime`, as in `_streamMemberAddress` and the collection view subscripts; new
`View`-returning generic APIs should keep this shape until 6.3 is dropped.

#### Extensible fast decimal conversion

*Recorded 2026-09-30.*

`StreamFastFloatConvertible` adds one requirement, `streamConvertDecimal(magnitude:exponent:negative:)`,
and a generic Eisel–Lemire kernel built through `BinaryFloatingPoint` supports `Float16`, `Float`,
`Double` and `Float80`, with a cold binary16 fallback correction. 1,017 tests pass. Measured on
x86_64 (Swift 6.3.3), before/after/after/before p50:

| Real payload | Mode | Before MB/s | After MB/s | Change |
| --- | --- | ---: | ---: | ---: |
| CITM catalog | bulk | 1638.5 | 1559.0 | -4.9% |
| CITM catalog | bulk discarding | 595.0 | 588.0 | -1.2% |
| Canada | bulk | 529.0 | 552.0 | +4.3% |
| Canada | bulk discarding | 342.0 | 336.0 | -1.8% |
| Mesh | bulk | 566.5 | 600.0 | +5.9% |
| Mesh | bulk discarding | 352.5 | 364.0 | +3.3% |
| Qwen 3 search tool call | bulk | 464.0 | 444.5 | -4.2% |
| Qwen 3 search tool call | bulk discarding | 112.0 | 106.5 | -4.9% |
| Twitter | bulk | 1210.0 | 1225.0 | +1.2% |
| Twitter | bulk discarding | 1358.0 | 1368.5 | +0.8% |

The aggregate is −0.2% with mixed per-case effects; ARM throughput was not measured. A follow-up
simplification removed 62 lines, kept the Float/Double instruction sequences identical, and measured
−0.1%.
## `StreamString` holds one reference

*Recorded 2026-10-06.*

`StreamInlineString` beat `StreamString` on its field rows (298 µs against 471) by being plain data.
A decomposition put most of the gap in the two arrays `StreamString` carried (`blocks` and `tail`):
an outlined call per member materialised, two dependent loads per inline test, and six
`swift_release` calls per record on teardown.

### The layout

*Recorded 2026-10-06.*

`StreamString` is now the 64 inline bytes, `storageBits`, and one optional `tail` reference (a
`StreamStringChunk` whose header carries the sealed blocks), `nil` while inline; 88 bytes → 80. The
inline test becomes `tail == nil`, a copy is one retain, and the blocked append is one uniqueness
check plus an inline `memcpy`. Promotion is one-way, a seal allocates the next tail immediately, and
the type is now `@unchecked Sendable`.

### The initialiser trap

*Recorded 2026-10-06.*

The first build had an outlined copy and destroy of `StreamString` in every member open, because an
`init()` that assigned its properties built `self` in a stack slot whose ARC ops were not paired.
Declaring every property's default and leaving `init()` empty removed the call.

### Measured (x86_64, pinned layout, best of 2 interleaved gated passes, wall p50)

*Recorded 2026-10-06.*

| row | before | after | Δ |
|---|---:|---:|---:|
| Real Twitter - bulk discarding | 458.5 µs | 448.0 µs | −2.3% |
| Real Twitter - bulk / 16KB chunks discarding | | | −0.4% / −0.1% |
| Real Twitter full - bulk discarding | 1,379 µs | 1,263 µs | −8.5% |
| Real Twitter generic - bulk discarding | 478.0 µs | 452.6 µs | −5.3% |
| Real GSoC 2018 - bulk discarding | 3,883 µs | 3,387 µs | −12.8% |
| Real GitHub events - bulk discarding | 75.1 µs | 65.2 µs | −13.2% |
| Real Qwen 3 structured response - bulk discarding | 37.9 µs | 33.3 µs | −12.1% |
| Real Qwen 3 workspace edit tool call - bulk discarding | 63.0 µs | 56.0 µs | −11.1% |
| Real LLM message - bulk discarding | 778.8 µs | 756.7 µs | −2.8% |
| Real LLM message - snapshot per 1400B chunk | 1,221 µs | 1,164 µs | −4.6% |
| Real CITM catalog - bulk discarding | 2,687 µs | 2,656 µs | −1.1% |
| Real Canada / Mesh - bulk discarding (controls) | | | +0.9% / +0.3% |
| Real Twitter full String storage - bulk discarding | 1,774 µs | 1,793 µs | +1.1% |
| Inline string Fields StreamString - bulk | 469.5 µs | 389.4 µs | −17.1% |
| Inline string Array StreamString short - bulk | 102.8 µs | 92.3 µs | −10.2% |
| Inline string Array StreamString medium - bulk | 356.1 µs | 302.8 µs | −15.0% |
| Inline string Dictionary StreamString short - bulk | 283.4 µs | 266.0 µs | −6.1% |
| Stream Long string - snapshot per byte | 527.4 µs | 348.7 µs | −33.9% |
| Fields of three strings, teardown only | 40.0 µs | 19.0 µs | −52.5% |

Malloc counts unchanged except GSoC (8,650 → 8,581); the `String storage` row's +1.1% is noise. ARM
was not measured. The remaining `Fields` gap (389 against ~300) is what only plain data has: teardown
visiting each element and an 80-byte member.

### `StreamInlineString` removed

*Recorded 2026-10-06.*

`StreamInlineString` (OS 26 only, fixed capacity, overflow failed the parse, its own erased sink
route) was removed; a bounded field is now a `StreamString` checked after the parse. Its sink code
shrank (`stringChunk` 332 → 203 bytes) and the parse stayed flat within placement noise (Twitter
−0.5..+0.7%, GSoC −1.4%, CITM +1.5%), malloc counts identical.

## Frames name their schema by position

*Recorded 2026-10-08.*

`enterField` returned a `StreamFrame` with a strong `schema` that the sink dropped, so a schema
built inside the closure could be freed while the parse wrote through it. `StreamFrame` now carries
`childIndex` into the entering schema's new `children` (or `reentering`, -1), so a frame's schema is
always owned by its parent, and the debug weak-reference audit is deleted. The trade-off: a
hand-written schema can no longer reach itself through another schema. With the new fields declared
last the parse is instruction-identical except `valueTarget()`'s `enterField` branch; a
hand-written 100,000-deep `enterField` row went 121.0 → 113.7 ns (−6%), macro rows within ±1%
(CITM +2.8%, bimodal). ARM was not measured.


## `StreamBase64Data`

*Recorded 2026-10-09.*

A base64 string decodes into its own type, `StreamBase64Data`, in the core (works without Foundation
and under Embedded), while `Data` keeps parsing a string as UTF-8 text. It accepts
`Data(base64Encoded:)`'s rule except `====`, reports rejection as `.conversionFailed` at the closing
quote, catches a string ending mid-group via the conversions rather than a string-end hook, and
compares only `bytes` for equality.

### The loop

*Recorded 2026-10-09.*

Each group is one four-byte load and four lookups into shifted 256-entry `UInt32` C tables ORed
together (modp_b64's layout), one compare to reject, one four-byte store. The table compares three
scalar loops on 1 MiB; the four-table loop won. The output staging and growth were then fixed
(heap staging on Linux, ten doublings).

| loop | µs | MB/s of text |
|---|---:|---:|
| 256-byte sextet table, shifts, three one-byte stores | 589 | 2,375 |
| four shifted tables, one four-byte store | **366** | **3,817** |
| the same, two groups per eight-byte load and store | 454 | 3,080 |

### Measured

*Recorded 2026-10-09.*

`Base64 1MiB` rows (x86_64, pinned layout, best of three gated passes, wall p50):

| row | first version | scalar (a510f496) | mallocs |
|---|---:|---:|---:|
| `StreamBase64Data` bulk | 578.6 µs | **441.1 µs** (3,175 MB/s) | 362 → 20 |
| `StreamBase64Data` per 1400B | 766.5 µs | **617.0 µs** (2,271 MB/s) | 1,029 → 30 |
| `StreamString` keeping the text, bulk | | 143.6 µs (9,791 MB/s) | 196 |
| `JSONDecoder` decoding `Data` | | 1,956.9 µs (714 MB/s) | 30 |
| `Data(base64Encoded:)` on the text alone | | 508.9 µs (2,751 MB/s) | 18 |

The scalar version was 4.4x `JSONDecoder` but three times the cost of keeping the text. Parser and
sink code instruction-identical; real-world rows within ±1.1%. ARM was not measured.

### The vector tier

*Recorded 2026-10-09.*

Muła and Lemire's block decoder runs before the scalar loop: eight groups per block with AVX2 (out of
line in `AVX2.c`) and sixteen with NEON (inline), handing any block with a non-alphabet byte back to
the scalar loop. Chunks now decode straight into spare capacity instead of staging. The first table
shows the kernels alone (one AVX2 block per iteration ships); the second the `Base64 1MiB` rows.

| kernel | 12 KB decoded | 96 KB | 1 MiB |
|---|---:|---:|---:|
| scalar four-table loop | 3,104 | 3,108 | 3,096 |
| AVX2, one block an iteration | **18,043** | **17,501** | 14,085 |
| AVX2, four blocks, one validity branch | 16,723 | 16,436 | **15,238** |

| row | scalar (a510f496) | AVX2, staged | AVX2, direct |
|---|---:|---:|---:|
| `StreamBase64Data` bulk | 442.4 µs | 168.8 µs | **167.6 µs** (8,382 MB/s) |
| `StreamBase64Data` per 1400B | 618.0 µs | 344.1 µs | **324.9 µs** (4,324 MB/s) |
| `StreamString` keeping the text, bulk | 144.3 µs | 144.0 µs | 144.5 µs |

Bulk is now 3.0x `Data(base64Encoded:)` and 11.7x `JSONDecoder`; per 1400B is still twice bulk.
Parser and sink functions instruction-identical; real-world rows within −0.2..+1.2%.

### On arm64

*Recorded 2026-10-13.*

On an M1 Pro the NEON kernel is bound by SIMD issue and Firestorm prices `tbl` by table width (first
table). The tables are now indexed by `text >> 2` (32 four-byte buckets), with `sli` packing and one
overlapping tail block replacing the scalar remainder; two blocks per iteration and aklomp's
128-entry lookup were measured and not taken. The `Base64 1MiB` rows went bulk +12.8%, per 1400B
+9.8%, with real-world rows within −0.7..+2.5%. The AVX2 kernel took the same tail block, checked
under Rosetta but not measured.

| instruction | cycles |
|---|---:|
| `add`, `sli`, one- and two-register `tbl`, one-register `tbx` | 0.26 |
| three-register `tbl` | 0.51 |
| four-register `tbl` | 0.78 |
| four-register `tbx` | 1.04 |

| kernel | 1.4 KB | 16 KB | 128 KB | 1.4 MB |
|---|---:|---:|---:|---:|
| first port: nibble classes, `/` compare, shift-OR packing | 14,237 | 13,661 | 13,664 | 13,689 |
| the same with `sli` packing | 14,913 | 14,330 | 14,373 | 14,387 |
| `text >> 2` buckets and `sli` packing | **17,244** | **16,535** | **16,536** | **16,632** |
| the same, two blocks an iteration, one validity branch | 17,181 | 16,727 | 16,779 | 16,811 |
| 128-entry `tbl`/`tbx` lookup (aklomp/base64's NEON64) | 14,740 | 14,133 | 14,152 | 14,139 |
| the load and store alone | 53,163 | 50,806 | 51,525 | 51,627 |

| row | first port (29d438cc) | buckets + `sli` | + tail block |
|---|---:|---:|---:|
| `StreamBase64Data` bulk | 162.3 µs | 143.6 µs | **143.9 µs** (9,716 MB/s) |
| `StreamBase64Data` per 1400B | 249.6 µs | 233.2 µs | **227.3 µs** (6,151 MB/s) |
| `StreamString` keeping the text, bulk | 106.6 µs | 106.8 µs | 105.9 µs |

### The storage

*Recorded 2026-10-14.*

Decoded bytes moved from `[UInt8]` to `StreamBase64Data.Storage`, a `ManagedBuffer` whose tail holds
the first bytes and whose later growth `realloc`s a `malloc` block; `bytes` is a
`RandomAccessCollection` view with array copy-on-write rules. Three traps first made it slower:
uniqueness asked after binding, `swift_beginAccess` on class fields, and returning the reference
from `reserve` (2,004 retains). Per 1400B −12.7% and 2,000 short values −14.7%, bulk unchanged;
parser code opcode-identical.

| row | `[UInt8]` | `Storage` | median p50 / min p0 |
|---|---:|---:|---:|
| `StreamBase64Data` bulk | 144.1 µs | 143.7 µs | −0.3% / 0.0% |
| `StreamBase64Data` per 1400B | 228.6 µs | **199.7 µs** (7,000 MB/s) | **−12.7% / −13.8%** |
| `StreamBase64Data`, 2,000 short values | 368.1 µs | **314.1 µs** | **−14.7% / −14.8%** |
| `StreamString` keeping the text, bulk | 107.1 µs | 105.2 µs | −1.9% / −0.2% |

## `StringInfo`: where a span sits in its string

*Recorded 2026-10-15.*

`StreamStringConvertible` now has the single requirement `streamAppend(utf8:info:)`, with
`StringInfo.flags` marking `.begin` and `.end`; `streamAppend(utf8:)` and `finishString` are gone.
The raw parser is unchanged; the first table maps the sink callbacks. The whole-string path lost
closure calls and retain pairs (`writeTableString` 113 → 71 instructions): typed Twitter full
`String` storage −13%, Twitter custom text −4.4%, mean −0.89% at p0 over 59 rows, nothing slower
than +0.7%. `StringInfoTests` holds the contract on every route.

| sink callback | before | now |
|---|---|---|
| `stringBegin` | `applyString(…, Span())` | the same call, carrying `.begin` |
| `stringChunk` | `applyString(…, bytes)` | the same call, carrying `[]` |
| `stringEnd` | `finishString?(…)`, nil for all ordinary storage | `applyString(…, Span(), .end)` |
| `string(_:)`, matched field, `custom` table entry or `delegated` member | open with an empty span, the bytes, then `finishString` if set | **one call** carrying `[.begin, .end]` |

| row | before | after | change |
|---|---:|---:|---:|
| Twitter full `String` storage, bulk | 1,294.6 µs | **1,126.3 µs** | **−13.0% / −12.9%** |
| Twitter full `String` storage, 16KB chunks | 1,305.4 µs | **1,136.0 µs** | **−13.0% / −12.7%** |
| Twitter custom text, bulk | 260.5 µs | **249.1 µs** | **−4.4% / −5.7%** |
| LLM message `String` storage, bulk | 641.8 µs | **615.5 µs** | **−4.1% / −4.8%** |
| LLM message `String` storage, snapshot per 1400B | 1,126.4 µs | **1,090.1 µs** | **−3.2% / −3.5%** |
| Qwen 3 workspace edit, bulk | 33.1 µs | 32.6 µs | −1.5% / −3.0% |
| Twitter escaped, byte by byte | 5,486.0 µs | 5,413.9 µs | −1.3% / −1.6% |
| LLM message, bulk | 390.9 µs | 393.7 µs | +0.7% / −1.2% |

### `.validatedUTF8`

*Recorded 2026-10-15.*

`StringInfo.Flags.validatedUTF8`, opt-in via `PartialSink(root:schema:validatedUTF8:)` and set by
`PartialsStream`, lets `String`'s conformance skip the SIMD validator for spans of 32 bytes or more.
Taking that path at every length first cost byte-fed LLM 22.6% from the `#available` runtime call.
LLM `String` storage +11.8..+17.6%, geomean +1.20% over 60 rows. Correction: the ASCII scan stays,
because without it `String(copying:)` marks the string non-ASCII.

| row | before | after | change |
|---|---:|---:|---:|
| LLM message `String` storage, bulk | 1,716 | **1,988** | **+15.9% / +17.4%** |
| LLM message `String` storage, 16KB chunks | 1,607 | **1,855** | **+15.4% / +17.0%** |
| LLM message `String` storage, snapshot per 16384B | 1,587 | **1,866** | **+17.6% / +16.8%** |
| LLM message `String` storage, snapshot per 1400B | 963 | **1,077** | **+11.8% / +12.3%** |
| Twitter full `String` storage, bulk | 551 | 570 | +3.4% / +2.9% |
| LLM message `String` storage, byte by byte | 30 | 31 | +3.3% / 0.0% |

---

## The generic API review: async termination fixed, four findings recorded

*Recorded 2026-09-16.*

A review of the public API surface above the JSON scanning kernels, measured on x86_64 Linux (ARM
unmeasured).

### Existing surface

*Recorded 2026-09-16.*

The table lists the public surface reviewed. Insertion-order dictionary equality, bytewise string
equality and the nil-subscript no-op are documented contracts, not bugs.

| Area | Available behavior |
| --- | --- |
| Raw events | `StreamParseSink`, whole/chunked strings, number tokens plus `NumberInfo`, advisory subtree skipping, commit boundaries, batching and replay |
| Typed streams | `PartialsStream`, snapshots, borrowed views, consuming finalization, allocation reuse/reset, synchronous byte/chunk collection, single-subscriber async partials |
| Conversion | Initial values, strict partial-to-value conversion, recursive defaulting, raw-representable enums, custom string/number/boolean/null conversion |
| Collections | `StreamArray` with random access, mutable elements and range replacement; insertion-ordered `StreamDictionary`; bridging to standard arrays and string-keyed dictionaries |
| Text | Blocked `StreamString`, UTF-8/scalar views, character iteration, comparison as `String` compares, bytewise search and prefix/suffix checks, interpolation and Codable |
| Standard types | Signed/unsigned integer widths including availability-gated 128-bit types, Float/Double, Bool, String, Optional, arrays and string-keyed dictionaries |
| Fixed storage | `InlineArray` and SIMD2/3/4 with exact JSON arity checks |
| Optional integrations | Foundation Data (decoded string UTF-8, not base64), Decimal, PersonNameComponents; CGFloat; Tagged; swift-collections initializers/bridges (not general parseable conformances) |

### Trivial fix

*Recorded 2026-09-16.*

`AsyncPartialsSequence.AsyncIterator.next()` now terminates after any thrown error, via a terminal
flag shared across iterator copies, with regression tests for each failure path.

### Bugs for discussion

*Recorded 2026-09-16.*

Four findings: (1) shared-tail appends after a copy overwrote each other's slots, since resolved by
the copy-on-write change below; (2) dictionary lookup changes canonical-equivalence behaviour once a
key stops being pending; (3) malformed UTF-8 character traversal can emit content twice; (4) public
indexing on `StreamArray` and `StreamEventBatch` lacks bounds checks. Reproductions live in
`GenericReviewTests.swift`; the two Unicode cases remain expected failures.

### Validation

*Recorded 2026-09-16.*

764 tests passed serially with four known issues; the parallel run tripped an allocation-count test
from suite interference. A paired before/after benchmark sweep (x86_64 Linux, ARM unmeasured)
showed raw/typed changes of −0.9..+1.9% and async −3.1..+6.6%; only the async driver changed.

#### Corpus throughput

*Recorded 2026-09-16.*

Median payload MB/s, original → patched, raw and typed.

| Corpus | Raw MB/s | Typed MB/s |
| --- | ---: | ---: |
| Twitter | 1177 → 1169 | 1345 → 1342 |
| Twitter escaped | 687 → 687 | 932 → 932 |
| Canada | 530 → 530 | 373 → 373 |
| CITM catalog | 1541 → 1528 | 636 → 649 |
| GSoC 2018 | 2791 → 2777 | 931 → 937 |
| GitHub events | 1394 → 1396 | 905 → 906 |
| LLM message | 2281 → 2283 | 1491 → 1490 |
| Mesh | 405 → 404 | 320 → 319 |

#### Async throughput

*Recorded 2026-09-16.*

Async rows, change from median wall time (positive is faster).

| Qwen 3 workload / chunk size | MB/s, original → patched | Throughput change |
| --- | ---: | ---: |
| search tool call - 16B chunks | 16 → 17 | +6.6% |
| search tool call - 256B chunks | 46 → 48 | +4.4% |
| search tool call - 64B chunks | 36 → 34 | -3.1% |
| structured response - 1400B chunks | 225 → 219 | -3.1% |
| structured response - 16384B chunks | 269 → 267 | -0.4% |
| structured response - 64B chunks | 64 → 63 | -1.1% |
| workspace edit tool call - 1400B chunks | 283 → 283 | -0.3% |
| workspace edit tool call - 16384B chunks | 344 → 344 | +0.3% |
| workspace edit tool call - 64B chunks | 64 → 63 | -2.2% |

---

## Landed: ordinary copy-on-write on streaming collection tails

*Recorded 2026-09-16.*

The shared-tail corruption from the review is fixed with ordinary copy-on-write, without writer
tokens or parser exemptions. Measured on x86_64 Linux; ARM unmeasured.

### Implementation

*Recorded 2026-09-16.*

`StreamArray.nextSlot()` makes the tail unique (checked before binding a strong reference) before
returning a writable slot; this covers every append path and `StreamDictionary` pending inserts.
Sealed blocks stay shared, and a shared tail copies only its initialized elements.

### Correctness

*Recorded 2026-09-16.*

769 tests passed with the two known Unicode failures; the corruption reproductions now pass, new
divergent-append and ownership tests were added, and a core-only Thread Sanitizer harness (64
workers × 16 rounds) reported no races.

### Assembly analysis

*Recorded 2026-09-16.*

On x86_64 Linux (ARM unverified), the roomy-tail path now calls `ensureUniqueTail` /
`swift_isUniquelyReferenced_native`; `openKnownSIMDDoubleElement` grew 1,035 → 1,151 bytes, and the
`Double` number appender grew as the table shows, with the check in its per-number loop.

| Property | Before | COW |
| --- | ---: | ---: |
| Function size | 742 bytes | 913 bytes |
| Stack allocation, excluding saved registers | 88 bytes | 120 bytes |
| Roomy-tail steady-state uniqueness check | None | Direct call to `swift_isUniquelyReferenced_native` |

### Benchmark method

*Recorded 2026-09-16.*

Baseline `e13ef7cd` against the COW tree over 52 rows. Typed Canada fell 12.8% and typed Mesh 10.5%
with unchanged allocation counts, retained 100-user states 11.8–14.2%, dictionary discard rows
5.7–9.4%; async and raw controls stayed within a few percent. A reverse-order confirmation (table)
reproduced the losses. The implementation was kept for review; inlining only the fast uniqueness
check or a scoped bulk-append API are the follow-ups named.

| Confirmation row | First sweep | Reverse-order repeat |
| --- | ---: | ---: |
| Dictionary 128 keys - discarding | -9.3% | -8.8% |
| Real Canada - bulk | -1.0% | -1.1% |
| Real Canada - bulk discarding | -12.8% | -12.7% |
| Real Mesh - bulk | +2.3% | +2.5% |
| Real Mesh - bulk discarding | -10.5% | -10.3% |
| Real Qwen 3 workspace edit tool call - bulk discarding | -5.6% | -2.4% |
| Retention 100 users - keep all | -14.2% | -14.5% |
| Retention 100 users - window 16 | -12.2% | -11.8% |
| Retention Mesh - window 16 | -5.0% | -5.5% |


#### Full paired sweep

*Recorded 2026-09-16.*

The full before/after sweep, by row group.

##### Real-world payloads

*Recorded 2026-09-16.*

| Benchmark | Before µs | COW µs | Throughput change | Mallocs before → COW |
| --- | ---: | ---: | ---: | ---: |
| Real CITM catalog - bulk | 1,133.57 | 1,101.82 | +2.9% | 17 → 17 |
| Real CITM catalog - bulk discarding | 2,648.06 | 2,723.84 | -2.8% | 2,291 → 2,291 |
| Real Canada - bulk | 4,247.55 | 4,292.61 | -1.0% | 17 → 17 |
| Real Canada - bulk discarding | 6,021.12 | 6,901.76 | -12.8% | 1,398 → 1,398 |
| Real GSoC 2018 - bulk | 1,197.06 | 1,177.60 | +1.7% | 17 → 17 |
| Real GSoC 2018 - bulk discarding | 3,497.98 | 3,510.27 | -0.4% | 8,650 → 8,650 |
| Real GitHub events - bulk | 46.94 | 45.53 | +3.1% | 17 → 17 |
| Real GitHub events - bulk discarding | 73.41 | 71.87 | +2.1% | 80 → 80 |
| Real LLM message - bulk | 471.30 | 458.50 | +2.8% | 17 → 17 |
| Real LLM message - bulk discarding | 721.41 | 727.55 | -0.8% | 592 → 592 |
| Real Mesh - bulk | 1,788.93 | 1,747.97 | +2.3% | 17 → 17 |
| Real Mesh - bulk discarding | 2,263.04 | 2,527.23 | -10.5% | 352 → 352 |
| Real Qwen 3 search tool call - bulk | 1.80 | 1.72 | +4.3% | 17 → 17 |
| Real Qwen 3 search tool call - bulk discarding | 5.45 | 5.36 | +1.6% | 23 → 23 |
| Real Qwen 3 structured response - bulk | 12.13 | 11.87 | +2.2% | 17 → 17 |
| Real Qwen 3 structured response - bulk discarding | 37.92 | 38.56 | -1.7% | 99 → 99 |
| Real Qwen 3 workspace edit tool call - bulk | 24.45 | 24.21 | +1.0% | 17 → 17 |
| Real Qwen 3 workspace edit tool call - bulk discarding | 61.79 | 65.44 | -5.6% | 122 → 122 |
| Real Twitter - bulk | 538.62 | 536.58 | +0.4% | 17 → 17 |
| Real Twitter - bulk discarding | 474.37 | 469.76 | +1.0% | 132 → 132 |
| Real Twitter escaped - bulk | 820.74 | 811.52 | +1.1% | 17 → 17 |
| Real Twitter escaped - bulk discarding | 602.11 | 592.38 | +1.6% | 125 → 125 |
| Real Twitter full - bulk discarding | 1,362.94 | 1,372.16 | -0.7% | 1,145 → 1,145 |

##### Retained collections and snapshot control

*Recorded 2026-09-16.*

| Benchmark | Before µs | COW µs | Throughput change | Mallocs before → COW |
| --- | ---: | ---: | ---: | ---: |
| Dictionary 128 keys - discarding | 56.35 | 62.11 | -9.3% | 33 → 33 |
| Dictionary 128 keys - keep all | 275.71 | 287.74 | -4.2% | 270 → 395 |
| Dictionary 128 keys - window 16 | 293.63 | 309.76 | -5.2% | 270 → 395 |
| Dictionary 32 keys - discarding | 15.98 | 17.25 | -7.3% | 29 → 29 |
| Dictionary 32 keys - keep all | 52.51 | 55.58 | -5.5% | 78 → 107 |
| Dictionary 32 keys - window 16 | 59.10 | 62.69 | -5.7% | 78 → 107 |
| Dictionary 512 keys - discarding | 225.15 | 248.45 | -9.4% | 39 → 39 |
| Dictionary 512 keys - keep all | 1,998.85 | 2,034.69 | -1.8% | 1,040 → 1,548 |
| Dictionary 512 keys - window 16 | 2,029.57 | 2,101.25 | -3.4% | 1,040 → 1,548 |
| Dictionary 8 keys - discarding | 5.33 | 5.66 | -5.7% | 24 → 24 |
| Dictionary 8 keys - keep all | 11.72 | 12.19 | -3.9% | 29 → 35 |
| Dictionary 8 keys - window 16 | 13.83 | 14.29 | -3.2% | 29 → 35 |
| Retention 100 users - keep all | 410.88 | 478.72 | -14.2% | 28 → 122 |
| Retention 100 users - window 16 | 502.27 | 571.90 | -12.2% | 28 → 122 |
| Retention 100 users - window 4 | 499.20 | 565.76 | -11.8% | 28 → 122 |
| Retention 100 users - window 64 | 498.18 | 569.34 | -12.5% | 28 → 122 |
| Retention 8KB document - keep all | 2,019.33 | 2,051.07 | -1.5% | 7,960 → 7,960 |
| Retention Mesh - window 16 | 153,000.00 | 161,000.00 | -5.0% | 603 → ≈70,000 |
| Retention Mesh capacity hint - window 16 | 170,000.00 | 181,000.00 | -6.1% | 4,130 → ≈77,000 |
| Stream Array of structs - snapshot per byte | 408.83 | 411.65 | -0.7% | 26 → 26 |

##### Async APIs

*Recorded 2026-09-16.*

| Benchmark | Before µs | COW µs | Throughput change | Mallocs before → COW |
| --- | ---: | ---: | ---: | ---: |
| API AsyncSequence Qwen 3 search tool call - 16B chunks | 33.98 | 34.49 | -1.5% | 29 → 29 |
| API AsyncSequence Qwen 3 search tool call - 256B chunks | 12.68 | 12.85 | -1.3% | 29 → 29 |
| API AsyncSequence Qwen 3 search tool call - 64B chunks | 16.96 | 16.59 | +2.2% | 29 → 29 |
| API AsyncSequence Qwen 3 structured response - 1400B chunks | 51.58 | 52.32 | -1.4% | 106 → 106 |
| API AsyncSequence Qwen 3 structured response - 16384B chunks | 44.00 | 44.00 | +0.0% | 105 → 105 |
| API AsyncSequence Qwen 3 structured response - 64B chunks | 180.48 | 176.38 | +2.3% | 105 → 105 |
| API AsyncSequence Qwen 3 workspace edit tool call - 1400B chunks | 83.78 | 84.42 | -0.8% | 128 → 128 |
| API AsyncSequence Qwen 3 workspace edit tool call - 16384B chunks | 68.42 | 69.50 | -1.6% | 128 → 128 |
| API AsyncSequence Qwen 3 workspace edit tool call - 64B chunks | 363.26 | 368.13 | -1.3% | 128 → 128 |

---

## Landed: synchronous iteration, scoped views and selective observation

*Recorded 2026-09-16.*

Adds a synchronous partials iterator, scoped views, and selective field observation. Swift 6.3.3 on
x86_64 Linux, single sweeps; ARM is untested.

### Synchronous iterator and scoped views

*Recorded 2026-09-16.*

776 tests passed, seven new. The first table is bulk controls; the second compares the iterator
(whole snapshots) against scoped views on the Qwen payloads. No scanner, sink or storage code changed.

| Payload | Baseline MB/s | New APIs MB/s | Throughput change |
|---|---:|---:|---:|
| CITM catalog | 636 | 624 | -1.9% |
| Canada | 326 | 359 | +10.0% |
| GSoC 2018 | 947 | 952 | +0.5% |
| GitHub events | 905 | 910 | +0.6% |
| LLM message | 1491 | 1522 | +2.1% |
| Mesh | 286 | 300 | +4.8% |
| Twitter full | 454 | 464 | +2.1% |

| Payload/chunk | Iterator MB/s | Scoped view MB/s |
|---|---:|---:|
| Qwen 3 search tool call - 16B chunks | 25 | 38 |
| Qwen 3 search tool call - 256B chunks | 67 | 82 |
| Qwen 3 search tool call - 64B chunks | 50 | 65 |
| Qwen 3 structured response - 1400B chunks | 250 | 266 |
| Qwen 3 structured response - 16384B chunks | 290 | 295 |
| Qwen 3 structured response - 64B chunks | 84 | 122 |
| Qwen 3 workspace edit tool call - 1400B chunks | 304 | 317 |
| Qwen 3 workspace edit tool call - 16384B chunks | 355 | 360 |
| Qwen 3 workspace edit tool call - 64B chunks | 84 | 132 |

### Selective observation

*Recorded 2026-09-16.*

788 tests passed, twelve new. The first projection/filtering build was slower than plain snapshots
from generic adapter overhead; the adapters now expose their bodies for specialization.

### Field parsing states and final validation

*Recorded 2026-09-16.*

810 tests passed. Opt-in observers run through a forwarding `FieldObservationSink` with a
constant-size tracker; the existing scanner, `PartialSink` and layouts are untouched. The tables
show bulk controls and the sync/async API rows: projection beats whole snapshots synchronously, rich
field tracking costs appreciably more, and async adapters stay slower than plain async snapshots.

| Bulk payload | Pre-API MB/s | Observation build MB/s | Throughput change |
|---|---:|---:|---:|
| CITM catalog | 636 | 639 | +0.3% |
| Canada | 326 | 334 | +2.2% |
| GSoC 2018 | 947 | 943 | -0.4% |
| GitHub events | 905 | 903 | -0.3% |
| LLM message | 1491 | 1459 | -2.2% |
| Mesh | 286 | 299 | +4.6% |
| Twitter full | 454 | 466 | +2.6% |

| Synchronous payload/chunk | Whole snapshots | Scoped views | Project + filter | Field state + filter |
|---|---:|---:|---:|---:|
| Qwen 3 search tool call - 16B chunks | 25 | 38 | 33 | 14 |
| Qwen 3 search tool call - 256B chunks | 71 | 83 | 75 | 53 |
| Qwen 3 search tool call - 64B chunks | 52 | 66 | 63 | 35 |
| Qwen 3 structured response - 1400B chunks | 250 | 269 | 262 | 217 |
| Qwen 3 structured response - 16384B chunks | 293 | 300 | 296 | 273 |
| Qwen 3 structured response - 64B chunks | 83 | 122 | 109 | 52 |
| Qwen 3 workspace edit tool call - 1400B chunks | 309 | 336 | 331 | 267 |
| Qwen 3 workspace edit tool call - 16384B chunks | 346 | 368 | 365 | 337 |
| Qwen 3 workspace edit tool call - 64B chunks | 84 | 133 | 125 | 57 |

| Async payload/chunk | Whole snapshots | Project + filter | Field state + filter |
|---|---:|---:|---:|
| Qwen 3 search tool call - 16B chunks | 16 | 12 | 9 |
| Qwen 3 search tool call - 256B chunks | 47 | 36 | 33 |
| Qwen 3 search tool call - 64B chunks | 33 | 27 | 23 |
| Qwen 3 structured response - 1400B chunks | 225 | 202 | 192 |
| Qwen 3 structured response - 16384B chunks | 265 | 248 | 246 |
| Qwen 3 structured response - 64B chunks | 61 | 50 | 37 |
| Qwen 3 workspace edit tool call - 1400B chunks | 287 | 258 | 241 |
| Qwen 3 workspace edit tool call - 16384B chunks | 344 | 328 | 313 |
| Qwen 3 workspace edit tool call - 64B chunks | 61 | 51 | 43 |

#### Final setup-guard confirmation

*Recorded 2026-09-16.*

After requiring complete field reflection, all 22 observer tests passed; field observation at 64-byte
chunks stayed costly (sync 35/52/57, async 23/39/41 MB/s) and bulk controls stayed near baseline.

| Bulk payload | Final confirmation MB/s |
|---|---:|
| CITM catalog | 639 |
| Canada | 334 |
| GSoC 2018 | 963 |
| GitHub events | 918 |
| LLM message | 1487 |
| Mesh | 299 |
| Twitter full | 465 |


### Review revision: shared boxing and generated field selection

*Recorded 2026-09-16.*

The observer now shares `AsyncPartialsSequence.Box<State>`, and the reflection SPI is replaced by a
macro-generated `streamObservationFields`. 811 tests passed. Measured against `e169dfd5` on x86_64
Linux (ARM unmeasured): async observer allocations fell by one per workload, sync observation was
2.7–4.7% slower, bulk controls −3.5..+2.3%, read as small mixed differences.

| Benchmark | Before MB/s | After MB/s | Throughput change |
| --- | ---: | ---: | ---: |
| API AsyncObservedField Qwen 3 search tool call - 64B chunks | 22 | 23 | +2.1% |
| API AsyncObservedField Qwen 3 structured response - 64B chunks | 41 | 39 | -2.8% |
| API AsyncObservedField Qwen 3 workspace edit tool call - 64B chunks | 41 | 43 | +3.6% |
| API AsyncSequence Qwen 3 search tool call - 64B chunks | 35 | 34 | -1.7% |
| API AsyncSequence Qwen 3 structured response - 64B chunks | 63 | 64 | +0.9% |
| API AsyncSequence Qwen 3 workspace edit tool call - 64B chunks | 63 | 64 | +1.3% |
| API ObservedField Qwen 3 search tool call - 64B chunks | 35 | 34 | -3.3% |
| API ObservedField Qwen 3 structured response - 64B chunks | 52 | 51 | -2.7% |
| API ObservedField Qwen 3 workspace edit tool call - 64B chunks | 58 | 55 | -4.7% |
| Real CITM catalog - bulk discarding | 636 | 616 | -3.1% |
| Real Canada - bulk discarding | 333 | 341 | +2.3% |
| Real GSoC 2018 - bulk discarding | 954 | 955 | +0.2% |
| Real GitHub events - bulk discarding | 900 | 902 | +0.4% |
| Real LLM message - bulk discarding | 1484 | 1500 | +1.1% |
| Real Mesh - bulk discarding | 299 | 289 | -3.5% |
| Real Twitter full - bulk discarding | 465 | 460 | -1.0% |

---

## Landed: completed-value conversions

*Recorded 2026-09-17.*

Adds `StreamCompletedValueConversion`, `ConvertedPartial` and
`@StreamParseableMember(completedConversion:)`; converted containers use their source schema with
completion records outside the parser frames. No scanning kernel changed.

### Tests

*Recorded 2026-09-17.*

834 tests passed with the two known Unicode issues, covering completion timing, split strings,
nested and duplicate conversions, optionals, error types, truncation and macro diagnostics.

### Assembly and implementation adjustment

*Recorded 2026-09-17.*

The first version grew frame push/pop from 88/65 to 857/393 bytes with schema retain/release on
every container, costing typed Canada ~15% and CITM ~9%. Checking conversion metadata in a borrowed
scope and outlining the conversion path brought push/pop to 121/85 bytes with no retain/release on
the ordinary path.

### Benchmark method

*Recorded 2026-09-17.*

Saved pre-change, initial and adjusted executables, Swift 6.3.3 on x86_64 Linux (ARM unmeasured),
median of three-second runs, plus paired Qwen rows with and without a `StreamString` → `String`
conversion.

### Final control results

*Recorded 2026-09-17.*

| Benchmark | Before MB/s | Final MB/s | Throughput change |
| --- | ---: | ---: | ---: |
| API AsyncObservedField Qwen 3 search tool call - 64B chunks | 23 | 22 | -4.5% |
| API AsyncObservedField Qwen 3 structured response - 64B chunks | 40 | 39 | -3.7% |
| API AsyncObservedField Qwen 3 workspace edit tool call - 64B chunks | 39 | 40 | +2.8% |
| API AsyncSequence Qwen 3 search tool call - 64B chunks | 35 | 35 | -1.7% |
| API AsyncSequence Qwen 3 structured response - 64B chunks | 64 | 62 | -2.9% |
| API AsyncSequence Qwen 3 workspace edit tool call - 64B chunks | 63 | 64 | +1.6% |
| API ObservedField Qwen 3 search tool call - 64B chunks | 35 | 34 | -1.8% |
| API ObservedField Qwen 3 structured response - 64B chunks | 52 | 51 | -0.9% |
| API ObservedField Qwen 3 workspace edit tool call - 64B chunks | 56 | 55 | -1.9% |
| Real CITM catalog - bulk | 1572 | 1543 | -1.8% |
| Real CITM catalog - bulk discarding | 619 | 620 | +0.1% |
| Real Canada - bulk | 544 | 523 | -3.9% |
| Real Canada - bulk discarding | 343 | 328 | -4.4% |
| Real GSoC 2018 - bulk | 2845 | 2853 | +0.2% |
| Real GSoC 2018 - bulk discarding | 963 | 960 | -0.3% |
| Real GitHub events - bulk | 1501 | 1476 | -1.5% |
| Real GitHub events - bulk discarding | 897 | 891 | -0.7% |
| Real LLM message - bulk | 2319 | 2337 | +0.7% |
| Real LLM message - bulk discarding | 1465 | 1602 | +9.3% |
| Real Mesh - bulk | 418 | 410 | -2.1% |
| Real Mesh - bulk discarding | 289 | 294 | +1.7% |
| Real Twitter - bulk | 1223 | 1213 | -0.9% |
| Real Twitter - bulk discarding | 1332 | 1341 | +0.7% |
| Real Twitter full - bulk discarding | 459 | 457 | -0.3% |

Typed CITM recovered to baseline and Twitter full −0.3%; typed Canada was −4.4% alongside −3.9% raw.
The initial container regression was mostly recovered.

### Opt-in conversion cost

*Recorded 2026-09-17.*

| Qwen workload, 64-byte chunks | Source only MB/s | Completed conversion MB/s | Throughput change |
| --- | ---: | ---: | ---: |
| Qwen 3 search tool call | 76 | 53 | -29.1% |
| Qwen 3 structured response | 128 | 120 | -5.9% |
| Qwen 3 workspace edit tool call | 124 | 119 | -4.2% |

The converted rows do extra work (conversion, retained result, larger snapshot); the small search
payload pays the most (~3.3 µs). Conversions are not promised to be zero-cost.

### Typed conversion errors and Embedded Swift

*Recorded 2026-09-17.*

`ConversionError` is now inferred from the strategy's typed `throws` (`Never` when nonthrowing), and
the conversion API is available under Embedded Swift, checked by the wasm smoke. Measured on x86_64
Linux (ARM unmeasured); typed rows below. A focused repeat put GSoC back near baseline, kept Canada
+7.6%, and left raw GitHub −5.3% unresolved with no raw parser logic changed.

| Typed payload | Before MB/s | Typed errors MB/s | Throughput change |
|---|---:|---:|---:|
| CITM catalog | 620 | 631 | +1.6% |
| Canada | 328 | 353 | +7.5% |
| GSoC 2018 | 958 | 902 | -5.9% |
| GitHub events | 885 | 896 | +1.2% |
| LLM message | 1590 | 1565 | -1.6% |
| Mesh | 294 | 291 | -1.1% |
| Twitter | 1348 | 1349 | +0.1% |
| Twitter full | 457 | 461 | +0.8% |

## Landed: a chunk-cut number hands the rest of its array back to `fuseNumberRun`

*Recorded 2026-11-09.*

`Real Mesh - 16KB chunks` ran 15% behind `Real Mesh - bulk`, raw and typed, and no other corpus
showed a chunking gap. A number the chunk cuts resumes in `.number`, and `consumeNumber` finished
it with `fuseAfterValue`, which sends the next number back to `.number` through the dispatcher —
one dispatch and one 16-byte whitespace scan per number, for the rest of the array. Mesh's arrays
hold 10–33K numbers, so every chunk boundary lands inside one and the whole remainder of the chunk
ran that way. `consumeNumber` now calls `fuseNumberRun` at an array's comma when two more bytes
are in the chunk, as the structural run's number arm does. Byte-fed input never has the two bytes
and takes `fuseAfterValue` as before.

Aligned builds, 3 interleaved rounds, median p0 (machine under build load, floor about ±2%):

| Row | Change |
| --- | ---: |
| Real Mesh - 16KB chunks | +16.3% |
| Real Mesh - 16KB chunks discarding | +16.3% |
| Real Mesh - bulk | -0.1% |
| Real Mesh - bulk discarding | -1.4% |
| Real Canada - 16KB chunks / discarding | -0.2% / -0.2% |
| Real Twitter - 16KB chunks / discarding | -0.3% / -0.1% |
| Real CITM catalog - 16KB chunks / discarding | -0.3% / -1.2% |
| Real Twitter escaped - byte by byte / discarding | -0.2% / -0.9% |
| Real LLM message - byte by byte / discarding | -1.6% / -0.0% |
| Fast Literals / Pretty printed users - byte by byte | +2.2% / +2.3% |
| Fast Escaped string / Long string - byte by byte | -1.5% / +0.0% |

## Landed: the sink's array appends prove the tail unique once per parse call

*Recorded 2026-11-09.*

"Landed: ordinary copy-on-write on streaming collection tails" put a uniqueness check in
`StreamArray.nextSlot()`, and the typed number-array and fixed-width element appends paid it per
element: an outlined `ensureUniqueTail` calling `swift_isUniquelyReferenced_native` through a dyld
stub. In the baseline profiles typed Mesh spent 5.2% in `isUnique`, 3.4% in the stub and 4.6% in
`ensureUniqueTail`, and Canada about 2.9%; CITM, GitHub, GSoC, LLM and Qwen showed at most 0.6%,
so the dictionary and string paths were left alone. Three changes:

- `nextSlot` inlines the test and outlines only the copy (`copySharedTail`), so every append path
  loses the `ensureUniqueTail` frame.
- `PartialSink.knownUniqueTail` holds the address of a tail block the sink has proved unique during
  the current parse call. `arrayDouble` / `arrayInt` appends and the SIMD element opens go through
  `nextSlot(knownUniqueTail:)`, which skips the runtime call on a hit. The address is forgotten at
  `commit()` (the end of every parse call), at `reset()`, and after an `onFieldRecognized` hook
  runs, since the hook is caller code that can copy a member mid-call. Debug builds still assert
  the claim.
- `appendHomogeneousInt` is `@_transparent`. With the extra `inout`, `@inline(__always)` stopped
  holding and `number` tail-called an outlined copy with its own five-pair prologue.

The `Double` hit path is `ldr` tail, `ldr` known, `cmp`, `b.ne`, `ldr` count, `ldr` capacity,
`cmp`, `b.ge`, `add`, with no call. Nine tests in `SinkTailUniquenessTests`; removing the
`commit()` / `reset()` clears fires the debug assert in them.

### Measured

*Recorded 2026-11-09.*

Typed rows, 3 rounds, p0 against 5a61414f. V1 is the inlined test, V2 adds `knownUniqueTail`. The
Mesh 16KB row includes the chunk-cut change, +16.4% alone.

| Row | V1 | V2 |
| --- | ---: | ---: |
| Real Mesh - bulk discarding | +10.6% | +13.4% |
| Real Mesh - 16KB chunks discarding | +28.3% | +31.6% |
| Real Mesh dynamic influences - bulk discarding | +7.5% | +9.3% |
| Real Canada - bulk discarding | +1.5% | +2.2% |
| Real Canada dynamic coordinates - bulk discarding | +1.4% | +1.8% |
| CITM, GitHub, GSoC, Twitter full | ~0 | ~0 |

V3 (`@_transparent`) against V2 in a second pass: Mesh +0.8%, Mesh 16KB +1.2%, Twitter full -4.1%
[-4.4 .. +0.2]. Full gate, aligned, 3 rounds on a quiet machine, V3 against 312c63d1:

| Row | Change |
| --- | ---: |
| Real Mesh - bulk discarding | +14.7% |
| Real Mesh - 16KB chunks discarding | +14.4% |
| Real Canada - bulk discarding | +2.2% |
| Real CITM catalog - bulk discarding | +1.7% |
| Every other row | -0.4% .. +2.3% |

In the same gate V3 against V2 read Mesh +1.0% and CITM typed +1.1%.

## Landed: the arm64 UTF-8 validator keeps every byte in registers

*Recorded 2026-11-09.*

`streamValidateUTF8Shimmed` built its first block, a short run and the tail in a 32-byte
zero-padded stack scratch. In the baseline binary that was a prologue saving x19–x22, a
stack-protector load and check, `stp q0, q0` and `bl memcpy` for the first block and again for the
tail, `ldur q` reloads that read 16 bytes back from byte stores (a store-forwarding failure), and
the three tables and the accumulator spilled around the tail's `memcpy`.

The run loop is now `stream_parsing_utf8_validate_neon` in the shim, and no byte goes through
memory. The first block's previous-byte views are `ext` against zero
(`stream_parsing_utf8_first_block_errors`). A run shorter than sixteen bytes is the sixteen bytes
ending at `to` with the lanes before `from` cleared, or, when fewer than sixteen bytes precede
`to`, assembled from overlapping loads inside the run (`stream_parsing_load_short_u8`). The tail
is the sixteen bytes ending at `to`, its views loads except for a 17- or 18-byte run, where they
are the first block shifted in from zero. The kernel reads `[0, to)` of `base`, which every
caller's base (the chunk, the parser's buffer, the `parse(byte:)` scalar) satisfies; a test runs
every length 0...80 at offsets 0...33 in an exactly sized allocation, and under ASan catches an
injected read past `to`. `streamValidateUTF8` became a frameless leaf.

Then `validateNonASCIIRun` inlines the kernel (`streamValidateUTF8Inline`), and the scalar walk and
the throw move to a static `@inline(never)` `failInvalidUTF8` in tail position. A valid run is one
call with a frame record, where it was two calls and six saved registers.

### Measured

*Recorded 2026-11-09.*

Variants, 3 interleaved rounds against 5a61414f, raw / typed. v1 is the kernel in the shim, v2
inlines it into `validateNonASCIIRun` with the walk outlined, v3 also outlines the throw:

| Row | v1 | v2 | v3 |
| --- | ---: | ---: | ---: |
| LLM message | +3.4% / +1.6% | +4.6% / +2.6% | +8.8% / +6.0% |
| Twitter | -1.8% / -1.6% (mixed) | | +2.8% / +2.6% |
| Twitter spaced | +0.8% / -1.5% | | +6.4% / +2.4% |
| GSoC 2018 | | -5.8% raw [-5.8 .. -1.6] | -1.7% / +0.7% |
| Twitter full (typed) | | | +1.7% |

An earlier pass of v1 alone read GSoC raw -4.6% [-5.9 .. +2.3] and LLM byte by byte -4.1%
[-4.2 .. +0.1] while `parse`, `consumeStructuralRun`, `consumeStructuralBlocks`,
`consumeStringRun`, `coalescedEscapedStringTail` and `validateNonASCIIRun` were opcode-identical
to the baseline; v3 left the byte-fed rows flat. Full gate, v3 against 5a61414f, 3 rounds:

| Row | Raw | Typed |
| --- | ---: | ---: |
| LLM message (bulk and 16KB) | +8.0% | +5.5% |
| Twitter | +2.8% | +2.4% |
| Twitter spaced | +4.8% | +3.3% |
| Twitter full, bulk / 16KB | | +1.7% / +2.2% |
| GSoC 2018 - 16KB chunks | -1.4% [-3.1 .. -1.3] | |
| Every other row | within ±1.6% | within ±1.6% |

## Landed: container members open with one copy and no closure retain

*Recorded 2026-11-09.*

Three changes on the typed layer's member and element open path.

- **Template copies.** `_streamCopyInitialize` takes the value-witness path above 128 bytes
  (was 1024). Below the threshold `initialize(to:)` stages the value, and from 64-byte structs with
  three refcounted fields up that compiled to a `memcpy` from the template to a stack temporary, a
  `memcpy` from the template to the slot, and an outlined `initializeWithCopy` of the temporary
  into a second, dead one, which is where the retains happen; only values of 48 bytes or fewer
  stayed inline. The same shape was in the `GitHubPayload.Partial?` prepare (721 B), the
  `CITMArea.Partial` element open (60 B) and the mid-size prepares (176 B).
  `_streamCopyInitializeSome` copies an optional template's payload through the payload's own
  witness plus its trivial tag bytes, skipping `Optional`'s generic witness; the optional-member
  prepare and the dictionary value open use it.
- **Field prepares.** `StreamFieldTable.prepares` holds each closure in a `_StreamFieldPrepareBox`,
  retained once and stored as an address, and `valueTarget` calls it through
  `_withUnsafeGuaranteedRef`. Loading the closure out of `UnsafePointer<StreamFieldPrepare?>` was
  an outlined copy (a retain), a call at maximal abstraction through a reabstraction thunk with both
  arguments spilled, and an outlined consume (a release), per member open.
- **Generic containers construct.** `StreamArray` and `StreamDictionary` set
  `_streamOpensByConstruction` and make `init()` / `streamInitialValue()` `@inlinable`. Their
  template copy was the generic struct witness walking every field through metadata, on every
  optional array or dictionary member and every array-of-arrays element opened.

### Measured

*Recorded 2026-11-09.*

Typed rows, median p0 against 5a61414f, 3 rounds. v1 is the copy changes, v2 adds the prepare box,
v3 adds the constructed containers, v4 is v3 with the threshold at 48 bytes. The first pass (v1, v2)
ran with the machine at load about 200; the second (v2, v3, v4) at low load.

| Row | v1 | v2, first pass | v2 | v3 | v4 |
| --- | ---: | ---: | ---: | ---: | ---: |
| CITM catalog | +1.0% | +11.5% | +11.6% | +24.9% | +19.8% |
| Qwen 3 structured response | +3.7% | +4.9% | +8.1% | +16.0% | +16.2% |
| Twitter full | +3.3% | +8.7% | +10.7% | +12.7% | +12.8% |
| GitHub events | +3.8% | +9.8% | +4.9% | +9.4% | +9.0% |
| GSoC 2018 | +4.5% | +6.5% | +6.6% | +6.9% | +7.0% |
| Qwen 3 workspace edit | +0.4% | -0.8% [-1.3 .. -0.5] | +3.2% | +6.6% | +6.6% |
| Twitter | -0.1% | +0.9% | +2.1% | +2.6% | +2.4% |
| Canada | -1.1% | +0.1% | ~0 | ~0 | ~0 |

### Rejected: a 48-byte copy threshold

*Recorded 2026-11-09.*

v4 against v3 cost CITM 4.1%: its 60–92 byte elements take the runtime path at 48 and prefer the
staged copy. A 256-byte threshold was built and not measured.

### Measured: the full gate

*Recorded 2026-11-09.*

v3 against 5a61414f, 3 rounds:

| Row | Change |
| --- | ---: |
| CITM catalog, typed bulk / 16KB | +24.8% / +25.0% |
| Twitter full, typed bulk / 16KB | +10.7% / +10.8% |
| Qwen 3 structured response, typed | +9.9% |
| GitHub events, typed | +9.5% |
| GSoC 2018, typed bulk / 16KB | +6.4% / +6.0% |
| Qwen 3 workspace edit, typed | +1.0% [+0.3 .. +7.8] |
| Twitter, Twitter escaped, Twitter spaced, typed | +0.8% .. +0.9% |
| LLM message, typed | +0.8% |
| Canada / Mesh, typed | +0.3% / +0.2% |
| GSoC 2018, raw bulk / 16KB | -1.6% / -1.5% |
| Canada, raw bulk / 16KB | -0.6% / -0.7% |
| Every other raw row | flat |

## Landed: the escaped string tail, 64 bytes at a time on arm64

*Recorded 2026-11-09.*

`coalescedEscapedStringTail` restarts its 16-byte scan at every escape and leaves it through a
data-dependent reduction: one mispredicted branch per escape. Census of the escaped tails:

| Payload | Bytes in escaped tails | Escapes | Shape |
| --- | ---: | --- | --- |
| LLM message | 96.4% | 14,222 simple, 0 `\u` | 546 tails, median 1,870 B; runs between escapes median 9 B, mean 68 B; 5,833 of 15,855 blocks hold an escape, 5,080 hold non-ASCII |
| GSoC 2018 | 47.7% | 13,721 simple, 1,292 `\u` | no non-ASCII; 16,108 of 23,973 blocks hold no escape |
| Twitter escaped | 36.7% | 1,228 simple, 31,818 `\u` | 10.4 escapes per block |

`stream_parsing_unescape_blocks` (`StreamParsingShims/Unescape.c`, out of line) copies string
content to the coalescing buffer 64 bytes at a time, decoding escapes and validating UTF-8 in the
same pass, with no branch on where the escapes are. Every block is stored whole, and two escapes
are decoded whether or not the block has two: an absent one is given position 64, where its stores
land past the output cursor. A third escape, a stop and `\uXXXX` (surrogate pairs included) take
one out-of-line walk of the block. UTF-8 is checked over the source with
`stream_parsing_utf8_block_errors`: one vector placed a byte ahead of the block's first non-ASCII
group, all four when the non-ASCII bytes span more than three groups, for sixteen blocks from any
block with a non-ASCII byte, and none in text without one. The result comes back in two registers
(bytes consumed; bytes produced shifted left two, with the reason in the low bits).

`JSONParser.coalescedEscapedBlocks` calls it at the top of the tail's loop, on entry and again
after the per-run loop takes a run of 64 bytes or more. The kernel hands the value back to the
per-run loop at the closing quote, at anything with a diagnostic, within 139 bytes of the chunk
end, and after sixteen blocks with no escape. The per-run loop is the fallback for all of them,
so error offsets are its own. x86_64 and the portable build keep the per-run loop alone.

Mutations of the carry, trimming, windowing, slot offset, quiet and invalid exits, the terminator
constant, the validation run and the `\u` rules were each caught by `EscapedTailBlockTests`.

### Rejected: a block kernel that branches on the escapes

*Recorded 2026-11-09.*

The first kernel (v1) branched on "this block is clean" (one `umaxv` over stops and raw bytes),
walked the stop mask with `ctz` otherwise, validated decoded output per stretch of non-ASCII
blocks, and was skipped when it made under 16 bytes of progress. Against 5a61414f, 3 rounds: LLM
raw -0.6% [-2.3 .. +3.3], typed -3.5% [-5.3 .. +1.3]; GSoC raw +4.0%, typed 0.0%; Qwen edit raw
+11.8%, typed +1.7%; Twitter escaped raw -3.8%, typed -3.7%. The kernel was 72.7% self time on raw
LLM, with the hot PCs at the landing pads of the clean-block branch and the mask walk's exit: the
same number of unpredictable events, one per block instead of one per escape, plus 3,069 validator
calls.

### Measured: where a block's time goes

*Recorded 2026-11-09.*

The kernel alone over every escaped tail, ns per 64-byte block:

| Kernel | LLM message | GSoC 2018 |
| --- | ---: | ---: |
| v3: branch-free, two escape slots, all four UTF-8 vectors on high blocks | 12.4 | 8.7 |
| v4: validation sticky for 16 blocks | 12.4 | 8.7 |
| v5: one UTF-8 vector at the first non-ASCII group | 9.70 | 8.65 |

Ablation of v4 on LLM, cumulative: without validation 7.67, then without the second slot 6.49,
without both slots 6.11. A clean all-ASCII block: 6.25 with the slots, 4.3 without. That puts
validation at 4.7 ns a block (38%), the slots at 1.6, the base at 4.5 and mispredicts at about 1.5.

### Rejected: breaking the carry recurrence with a predicted branch

*Recorded 2026-11-09.*

LLM 9.66 → 9.82 ns a block, clean 6.44 → 6.40. The loop is uop-throughput bound (about 110 uops,
IPC about 5.5), not latency bound.

### Landed: long runs without an escape go back to the per-run loop

*Recorded 2026-11-09.*

On a synthetic 1 MB value after one escape the whole parse ran 9,871 MB/s with v5 against 24,526
for the baseline: every block pays for two escapes it does not have, and the 16-byte scan pays for
none and does not copy a run longer than the buffer. v6 returns `QUIET` after N escape-free blocks
(24,125 MB/s on that value at N = 8). Whole parse, raw MB/s, two passes:

| Payload | Base | N = 4 | N = 8 | N = 16 |
| --- | ---: | ---: | ---: | ---: |
| GSoC 2018 | 4669 / 4778 | 4568 / 4696 | 4633 / 4751 | 4620 / 4756 |
| LLM message | 3526 / 3604 | 4183 / 4315 | 5136 / 5228 | 5053 / 5270 |
| Qwen 3 workspace edit | 1982 / 2007 | 2051 / 2062 | 2065 / 2065 | 2073 / 2075 |
| Twitter | 2225 / 2227 | 2253 / 2239 | 2253 / 2220 | 2259 / 2239 |
| Synthetic, an escape per 256 B | 9721 / 9696 | 8283 / 8595 | 9431 / 9462 | 9768 / 9747 |

N = 16 landed.

### Rejected: skipping the escape slots inside the kernel after a quiet stretch

*Recorded 2026-11-09.*

Clean blocks fell to 3.67 ns, but LLM went 9.68 → 10.1 ns a block with N = 16 and 11.3 with N = 2.

### Landed: `\uXXXX` decoded in the kernel, no entry heuristic, the result in registers

*Recorded 2026-11-09.*

Stopping at each `\u` for the caller to decode cost 17.3 ns an escape (out and back in, the block
read twice); GSoC's 1,292 make that 22 µs, 3.2% of its raw parse. Decoding in the kernel's walk
took a synthetic `\u` every 256 bytes from 168.6 to 150.0 µs; outlining that decode measured
161–163 against 145–150 µs and was not kept. Removing the entry heuristic (skip the kernel after a
call that made under 16 bytes of progress) took raw Twitter escaped 1284 → 1447 MB/s (+12.7%) and
typed 1859 → 1942 (+4.7%). Returning the result in two registers instead of through a pointer (no
address-taken local, no stack protector) took raw Qwen edit to 2105 MB/s, from 2007 at baseline
and 2045 before it, and typed to 837, from 845 at baseline and 821 before it.

### Rejected: declining values that end inside their first block

*Recorded 2026-11-09.*

Typed Qwen edit 821 → 753 / 805 MB/s.

### Measured: the gate

*Recorded 2026-11-09.*

Aligned, 3 rounds, median p0 [range] against 5a61414f. v7 is the quiet-run kernel before the
`\u` decode; v9 is what landed. The Mesh 16KB rows belong to the chunk-cut change and are left out.

| Row | v7 raw / typed | v9 raw | v9 typed |
| --- | ---: | ---: | ---: |
| LLM message - bulk | +44.8% / +25.3% | +43.5% [+43.3 .. +43.7] | +25.4% [+25.4 .. +32.9] |
| LLM message - 16KB chunks | +44.9% / +24.7% | +44.4% [+43.8 .. +44.4] | +25.2% [+24.5 .. +25.7] |
| LLM message - byte by byte | 0.0% / -0.2% | +0.2% | +1.8% |
| Twitter escaped - bulk | -1.4% / -0.9% | +12.9% [+12.7 .. +12.9] | +5.8% [+5.8 .. +5.9] |
| Twitter escaped - byte by byte | -1.0% / -0.5% | +0.4% | +0.3% |
| Qwen 3 workspace edit - bulk | +1.1% / -2.0% | +3.5% [+2.7 .. +6.6] | -0.6% [-0.8 .. -0.4] |
| GSoC 2018 - bulk | -1.7% / +0.2% | -0.4% [-0.7 .. +1.8] | +0.4% [+0.3 .. +1.9] |
| GSoC 2018 - 16KB chunks | -0.7% / +0.4% | +1.1% | +1.1% |
| GitHub events - bulk | +1.7% / -0.4% | +1.4% | +1.2% |
| Twitter - bulk | +0.8% / +0.1% | +0.9% | +0.2% |
| Twitter spaced - bulk | +1.1% / +1.4% | +1.3% | +1.0% |
| Twitter full - bulk / 16KB (typed) | +0.3% | | +0.9% / +1.1% |
| CITM catalog - bulk | 0.0% / -0.1% | +0.1% | +0.3% |
| Canada - bulk | -0.4% / -1.2% | -0.6% | -0.3% |
| Mesh - bulk | 0.0% / -0.3% | -0.3% | +0.2% |
| Qwen 3 structured response - bulk | 0.0% / +0.7% | 0.0% | +1.0% |

The typed gain is half the raw one: the flush into `StreamString` is a second copy the kernel does
not touch. The three UTF-8 table getters are calls in out-of-module sink specialisations, three
`bl` per kernel entry.

## Landed: whole table strings copied without `memmove`; long-key tails compared by word

*Recorded 2026-11-09.*

In the baseline binary `PartialSink.writeTableString` called the `streamAppend` specialisation,
whose inline path was a `bl memmove` through a stub; `appendBlocked` called
`swift_isUniquelyReferenced_native` and `memmove` per iteration and saved 12 callee-saved
registers. `streamFieldTailMatches` was an 8-byte loop followed by a byte loop.

- `writeTableString` appends through `StreamString.appendWhole(utf8:)`. A value that stays inline
  (at most 64 bytes) is copied by `streamCopyShortBytes`: overlapping 16-byte moves from both ends
  and an 8/4/2/1 ladder below, never reading past the span. One that promotes from empty takes one
  exact allocation and one copy in `promoteWholeInlineStorage`, skipping `appendBlocked`'s
  uniqueness call and loop.
- `streamFieldTailMatches` finishes a key longer than a word with 8-byte compares and one last
  overlapping word ending at the key's end. It stays `@inline(never)`.

The chunk path (`append(utf8:)`, `appendBlocked`) is unchanged.

### Rejected: a copy ladder on the chunk append path

*Recorded 2026-11-09.*

v1 put the ladder on the inline path and on the blocked fragments; `stringChunk` then stopped
inlining `streamAppend`. Under load (200–260), 3 rounds: GSoC +2.6%, GitHub +4.4%, Qwen edit
+6.2%, Twitter full +3.7%, LLM byte by byte -6.9%. v5 kept the ladder there with the inline
ladder outlined into `appendInline`, the blocked one into `streamCopyFragment`, the exact
allocation and the word tail compare; against base on a quiet machine: GSoC +3.0%, GitHub +4.7%, Qwen structured +5.5%,
Qwen edit +5.9%, Twitter full +3.9%, LLM bulk -3.3% [-3.3 .. +1.1], LLM byte by byte -9.9%
[-13.6 .. -9.8]. In the baseline `parse<PartialSink>` a byte-fed chunk appends with the constant
length 1, which folds the `memmove` to one `strb`, inline and in the inlined `appendBlocked`. An
outlined ladder makes that a call per byte; with the ladder in `appendBlocked`'s body, `parse` no
longer inlines it and a byte-fed chunk pays a call that saves 12 registers.

### Rejected: `streamFieldTailMatches` inlined

*Recorded 2026-11-09.*

With `@inline(__always)`, `PartialSink.key` went from 235 to 188 instructions and from 12
callee-saved registers to 6, but the linear scan became a call to an out-of-line
`streamMatchField`. 3 rounds, load 50–130: Twitter -5.3% [-5.3 .. -2.6] and Twitter escaped -6.4%
[-7.5 .. -3.4]; with the inline ladder outlined as well, -6.1% and -5.0%.

### Measured

*Recorded 2026-11-09.*

Attribution against 312c63d1, 3 rounds, load about 5, typed rows. v7 is `appendWhole` alone, v6
adds the word tail compare:

| Row | v7 | v6 |
| --- | ---: | ---: |
| GSoC 2018 | +2.8% [+2.8 .. +3.0] | +2.8% |
| GitHub events | +4.8% [-0.9 .. +5.9] | +5.4% [+4.9 .. +6.0] |
| Qwen 3 structured response | +5.4% [-0.7 .. +7.6] | +4.7% [+4.0 .. +4.7] |
| Qwen 3 workspace edit | +3.7% | +4.7% [+2.7 .. +4.9] |
| Twitter | +0.8% | +0.7% |
| Twitter full | +2.4% [+2.4 .. +2.7] | +4.0% [+3.8 .. +4.6] |
| CITM catalog | +0.2% | +0.4% |

The tail compare alone (v7 → v6): Twitter full +1.6% [+1.3 .. +1.8], the rest noise. Full gate,
v6 against 312c63d1, 3 rounds:

| Row | Change |
| --- | ---: |
| Twitter full, typed bulk / 16KB | +4.3% / +4.6% |
| GitHub events, typed | +5.4% |
| Qwen 3 workspace edit, typed | +5.3% |
| Qwen 3 structured response, typed | +4.0% |
| GSoC 2018, typed bulk / 16KB | +2.7% / +3.0% |
| LLM message, typed | +0.9% |
| Twitter, typed | +0.8% |
| Byte-by-byte rows | 0 |
| LLM message, raw bulk and 16KB | -2.6% [-2.9 .. -0.9] |
| GSoC 2018, raw | +1.6% .. +1.9% |

The raw code is byte-identical in this build; `streamStringRun` and `streamStringRunStaging` moved
by 64 bytes (64 mod 128), so the two raw rows are 128-byte line placement.

## Landed: a number's digit runs finish in one SWAR word

*Recorded 2026-11-09.*

Census of the tokens that miss the short integer kernel (anything but an unsigned integer of at
most eight digits):

| Payload | Tokens | Shapes |
| --- | ---: | --- |
| Canada | 111,120 | (2 int, 15 frac) 86.6K, (3, 14) 14K, (2, 14) 7.5K, (3, 6) / (2, 6) ~1.9K |
| Mesh | 36,000 | 1 int digit + 11–13 frac ~27K, `x.y` 4.1K, 10-digit integers 3.6K |
| CITM catalog | 13,485 | 9-digit integers 13.2K, 13-digit 243 |
| Twitter | 467 | 10-digit integers 225, 18-digit 197 |

`streamAccumulateDigits` gives each eight bytes before the token end one SWAR class test
(`streamDigitClass`) that serves both outcomes. All numerals is a full block, converted from the
same subtraction (`streamEightDigitValue`); otherwise the run ends inside the word, and its leading
numerals are one shift, one conversion and one multiply by 10^count
(`streamAccumulateLeadingDigits`, with `stream_parsing_pow10_u64`). With fewer than eight bytes
left, the eight ending at the token end are read and shifted down. In the integer segment one byte
left is one step (CITM's nine-digit ids). Only a buffer shorter than eight bytes keeps the byte
loop. This replaces the SIMD eight-digit block, whose class test could not be reused, and the
per-digit loop of dependent multiplies. `emitGeneralNumber` went from 34 NEON instructions to 2
(320 → 416 instructions) in the `FastCountingSink` specialisation and from 128 to 0 (1,280 →
1,664) in `PartialSink`'s.

### Rejected: a fixed-extent kernel in front of the walk

*Recorded 2026-11-09.*

v1 parsed `[-]` 1–16 digits, or `[-]` 1–8 digits `.` 1–15 digits, whole at the top of
`emitGeneralNumber`: the dot found as the last `.` in the 16 bytes ending at the token end, three
masked 8-digit SWAR conversions and one validation test. 3 rounds against 312c63d1: Canada raw
+1.4%, typed -12.6%; Mesh raw -9.0%, typed -5.2%; CITM raw -8.8%, typed -4.3%; Separators numbers
-16% .. -22%. It was about 110 instructions a token against the walk's 80 on predictable shapes,
and `walkNumber` was outlined with a 64-byte copy of `self`.

### Measured

*Recorded 2026-11-09.*

v2 added the partial word and kept the SIMD block; v3 uses the SWAR class test for both; v5 adds
the one-byte step in the integer segment. Raw / typed against 312c63d1:

| Row | v2 (3 rounds) | v3 (3 rounds) | v5 (5 rounds) |
| --- | ---: | ---: | ---: |
| Canada | +10.6% / +2.9% | +13.8% / +3.5% | +13.8% / +3.0% |
| Mesh | +1.0% .. +1.2% / +2.4% .. +2.6% | +2.0% / +1.7% | / +1.7% |
| CITM catalog | -2.6% / -0.7% .. -1.3% | -2.2% / -1.3% | +0.6% / +0.7% |
| Separators numbers | -2% .. -4% | raw +24.5%, +30.0%; typed +15.1%, +18.1% | |

v3 against v2: Separators +30% .. +36% raw, Canada raw +2.8%. v5 against v3: CITM raw +2.8%,
typed +2.0% in every round; Canada and Mesh 0.

### Rejected: the one-byte step in every segment

*Recorded 2026-11-09.*

v4 against v3: CITM +2% .. +3%, Canada typed -1.7%: the fraction tails it never hits paid the
branch.

### Measured: the full gate

*Recorded 2026-11-09.*

v5 against 312c63d1, 3 rounds, quiet machine (load 4–6):

| Row | Change |
| --- | ---: |
| Canada, raw bulk / 16KB | +13.8% / +13.8% |
| Canada, typed bulk / 16KB | +3.1% / +2.9% |
| Mesh, typed bulk / 16KB | +1.7% / +1.7% |
| Mesh, raw | +0.5% |
| CITM catalog | +0.5% .. +1.3% |
| Every other row | -0.4% .. +0.7% |

## Measured: the tail memo, the UTF-8 registers, the member opens and the escaped-tail kernel together

*Recorded 2026-11-09.*

The first four changes above (the sink's tail memo, the register-only UTF-8 validator, the member
opens, the escaped-tail kernel) plus the chunk-cut number change, against 5a61414f. Aligned
builds, 3 interleaved rounds on a quiet machine, median p0 [per-round range]. The digit-run and
table-string changes are not in this build. The Mesh 16KB rows include the chunk-cut change.

| Row | Change |
| --- | ---: |
| Real CITM catalog - 16KB chunks | +0.1% [+0.1 .. +0.1] |
| Real CITM catalog - 16KB chunks discarding | +25.4% [+25.3 .. +29.3] |
| Real CITM catalog - bulk | +0.1% [+0.1 .. +0.1] |
| Real CITM catalog - bulk discarding | +25.6% [+25.5 .. +28.4] |
| Real Canada - 16KB chunks | -0.6% [-0.7 .. -0.5] |
| Real Canada - 16KB chunks discarding | +1.8% [+1.7 .. +1.8] |
| Real Canada - bulk | -0.6% [-0.6 .. -0.6] |
| Real Canada - bulk discarding | +1.8% [+1.6 .. +1.8] |
| Real GSoC 2018 - 16KB chunks | +1.1% [+1.1 .. +1.2] |
| Real GSoC 2018 - 16KB chunks discarding | +5.5% [+5.4 .. +5.5] |
| Real GSoC 2018 - bulk | -0.0% [-0.0 .. -0.0] |
| Real GSoC 2018 - bulk discarding | +5.6% [+5.4 .. +5.8] |
| Real GitHub events - bulk | +0.7% [+0.5 .. +1.0] |
| Real GitHub events - bulk discarding | +9.7% [+9.3 .. +10.2] |
| Real LLM message - 16KB chunks | +42.7% [+42.4 .. +43.4] |
| Real LLM message - 16KB chunks discarding | +23.1% [+23.0 .. +23.1] |
| Real LLM message - bulk | +43.0% [+42.6 .. +43.1] |
| Real LLM message - bulk discarding | +23.7% [+23.0 .. +24.0] |
| Real LLM message - byte by byte | +0.1% [+0.1 .. +0.1] |
| Real LLM message - byte by byte discarding | -0.4% [-0.6 .. -0.0] |
| Real Mesh - 16KB chunks | +17.4% [+17.3 .. +17.7] |
| Real Mesh - 16KB chunks discarding | +32.8% [+32.7 .. +32.9] |
| Real Mesh - bulk | +0.1% [-0.2 .. +0.4] |
| Real Mesh - bulk discarding | +14.7% [+14.6 .. +14.7] |
| Real Qwen 3 structured response - bulk | +0.0% [+0.0 .. +0.8] |
| Real Qwen 3 structured response - bulk discarding | +9.2% [+8.9 .. +9.6] |
| Real Qwen 3 workspace edit tool call - bulk | +3.5% [+3.1 .. +4.3] |
| Real Qwen 3 workspace edit tool call - bulk discarding | -0.1% [-0.4 .. +0.1] |
| Real Twitter - 16KB chunks | +3.0% [+2.9 .. +3.0] |
| Real Twitter - 16KB chunks discarding | +3.0% [+3.0 .. +3.1] |
| Real Twitter - bulk | +3.0% [+2.8 .. +3.1] |
| Real Twitter - bulk discarding | +3.0% [+2.9 .. +3.2] |
| Real Twitter escaped - bulk | +11.7% [+11.6 .. +12.3] |
| Real Twitter escaped - bulk discarding | +6.3% [+6.2 .. +6.4] |
| Real Twitter escaped - byte by byte | +0.2% [+0.2 .. +0.3] |
| Real Twitter escaped - byte by byte discarding | +0.2% [+0.1 .. +0.3] |
| Real Twitter full - 16KB chunks discarding | +13.2% [+13.0 .. +13.3] |
| Real Twitter full - bulk discarding | +13.1% [+12.7 .. +13.4] |
| Real Twitter spaced - bulk | +4.9% [+4.8 .. +5.1] |
| Real Twitter spaced - bulk discarding | +3.9% [+3.8 .. +4.1] |

## Landed: a run of `\u` escapes decoded in one call, hex quads in a general-purpose register

*Recorded 2026-11-10.*

`twitterescaped` holds 31,818 `\u` escapes in 1,715 runs (mean run 18.5) and 1,228 simple
escapes; 31,770 of the `\u` escapes are three-byte scalars, 28 two-byte, and 10 are surrogate
pairs. The coalescing tail answered each one by decoding it, scanning a zero-length run, reading
the next backslash and calling back in.

- `coalescedUnicodeEscapeEnd` keeps decoding while the next bytes are another escape it can take
  whole (a `\uXXXX`, a surrogate pair, or a simple escape), with the buffer's fill count held in a
  register, and returns where the first escape it cannot take starts. Which escapes fall back to
  the per-byte states, and every error offset, are unchanged. The unbuffered arm (a key's escape)
  keeps `fusedUnicodeEscapeEnd`, one escape per call.
- `streamHexQuad` validates and decodes four digits with SWAR range tests in one 32-bit register
  instead of SIMD4, whose result crossed from a vector register (`uminv` + `fmov`, `addv` + `fmov`).

Profile of raw Twitter escaped with v3: the tail 17% → 3.6%, the staging scan 8.2% → 2.2%, the
escape function 29% (it absorbs `bufferStringScratch`). New tests: the hex quad against a
per-character decode on every byte in every lane, a `\u` run cut at every offset with 64- and
4096-byte buffers, a run delivered as one chunk.

### Measured

*Recorded 2026-11-10.*

Variants against 312c63d1, aligned, 3 rounds, median p0. v0 is the SWAR hex quad alone, v1 the run
loop with the SIMD4 quad, v2 the loop with the SWAR quad, v3 adds simple escapes inside the run
(landed), v5 decodes two escapes a step (below).

| Row | v0 | v1 | v2 | v3 | v5 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Twitter escaped - bulk (raw) | +0.8% | +14.8% | +29.8% | +29.4% | +34.9% |
| Twitter escaped - bulk discarding (typed) | +1.5% | +14.9% | +14.9% | +16.9% | +18.6% |
| Fast Unicode escaped string - bulk | +5.4% | +35.7% | +95.0% | +90.3% | +54.4% |

Gate, v3 against 312c63d1 (load 30–130): Twitter escaped +33.0% [+29.6 .. +33.4] raw, +22.0%
[+17.1 .. +22.1] typed. No other row was beyond -2.5% in more than one gate (GitHub raw -4.0% here,
+1.0% in another; GSoC typed -3.1% here, +5.6% in the other).

### Measured: on top of the unescape kernel

*Recorded 2026-11-10.*

With the unescape kernel in place the run loop sees only the escapes the kernel hands back. 9e1e98dc
against 9e1e98dc plus this change, aligned, 3 rounds, median p0 [per-round range]:

| Row | Change |
| --- | ---: |
| Real Twitter escaped - bulk | +5.5% [+5.5 .. +6.0] |
| Real Twitter escaped - bulk discarding | +3.8% [+3.7 .. +5.1] |
| Real Twitter escaped - byte by byte | +9.1% [+9.0 .. +13.2] |
| Real Twitter escaped - byte by byte discarding | +0.1% [-0.1 .. +4.2] |
| Fast Unicode escaped string - bulk | +57.3% [+53.6 .. +58.5] |
| Fast Escaped string - bulk | -1.8% [-2.7 .. +0.0] |
| Real GitHub events - bulk | -1.7% [-5.7 .. -0.2] |
| Real GitHub events - bulk discarding | -1.9% [-4.6 .. -0.2] |
| Real GSoC 2018 - bulk / discarding | -0.3% [-5.8 .. +0.1] / -0.0% [-5.6 .. +0.4] |
| Real LLM message - bulk / discarding | -0.6% [-5.2 .. +0.5] / +0.0% [-5.3 .. +1.6] |
| Real LLM message - byte by byte / discarding | +0.6% [-3.4 .. +2.5] / +0.1% [-4.1 .. +0.1] |
| Real Twitter - bulk / discarding | -0.2% [-1.2 .. -0.2] / -0.1% [-1.0 .. -0.1] |

The byte-by-byte path cannot reach the run loop, which needs the escape's six bytes in the chunk;
the same row read +8.6% to +9.1% in three other gates this session whose changes did not touch it
(see "Rejected: six reworks of the structural block walk").

### Rejected: two escapes a step

*Recorded 2026-11-10.*

v5 decodes two `\u` escapes a step (`streamHexQuadPair`, a 64-bit SWAR word) and breaks on any
surrogate. v6 also takes a scalar then a surrogate singly and a pair whole; the compiler
if-converted `utf8Word` to `csel`, so the fill count depended on the decode. v7 takes a pair as one
12-byte unit with its own four-byte encoder. Against 312c63d1, 3 rounds (two passes where two
numbers are given):

| Row | v3 | v5 | v6 | v7 |
| --- | ---: | ---: | ---: | ---: |
| Twitter escaped - bulk (raw) | +29.4% | +36.2% / +34.6% | +28.0% | +32.4% |
| Twitter escaped - bulk discarding (typed) | +16.9% / +16.8% | +19.2% / +18.9% | +14.8% | +17.1% |
| Fast Unicode escaped string - bulk | +90.0% / +91.3% | +53.5% / +53.5% | +58.3% | +96.2% |
| GSoC 2018 - bulk | -0.2% | -0.2% | | -2.2% |

v7 against v5: Twitter escaped -1.6% / -1.5%, the synthetic row +27.9%. v3 landed.

## Landed: the skip classifier's masks from a deinterleaved load

*Recorded 2026-11-10.*

`stream_parsing_classify_skip_block` loads its block with `vld4q_u8`, so vector j lane i holds byte
4i + j, and builds each of its five masks with `stream_parsing_movemask4_deinterleaved`: three
shift-right-inserts stack the four vectors' top bits into one lane's high nibble, a fourth copies
the nibble down, and `shrn #4` packs the word. That replaces four `and`s and three `addp`s per mask.
Only bit 7 of each lane is read, so the bracket class, which is bit 7 of the class byte, needs no
test, and the accepted test lowers to one `cmtst` instead of `and` / `cmeq` / `bic`. The skip loop
advances by 64 whatever the masks say, so it runs at the kernel's throughput and the extra latency
of `ld4` is hidden.

The kernel alone, ns per 64-byte block, min of 30 repetitions (load about 100). The dependent
column chains each block's quote mask into the next address:

| Variant | Twitter | CITM | GSoC | LLM | Twitter, dependent |
| --- | ---: | ---: | ---: | ---: | ---: |
| four loads, `movemask4` (base) | 8.56 | 8.03 | 6.73 | 4.97 | 16.01 |
| `ld4` + shift-insert | 7.93 | 7.05 | 6.85 | 5.22 | 17.77 |
| `ld4` + shift-insert, brackets from bit 7 (landed) | 7.61 | 6.75 | 6.74 | 5.20 | 17.60 |
| `uzp`, brackets from bit 7 | 7.87 | 6.92 | 6.94 | 5.42 | |

GSoC and LLM blocks are mostly inside strings, where the kernel returns after two masks; `ld4`
gains nothing there. Every corpus at 64 phases under zero and chained carries, 1 MB of random bytes,
and every byte value at every position classify identically. `BlockClassifierTests` holds both
classifiers, field by field, to a byte-at-a-time restatement; swapping one shift-insert's operands
fails it.

### Measured: the gate

*Recorded 2026-11-10.*

Against 9e1e98dc, aligned, 3 rounds, median p0:

| Row | Change |
| --- | ---: |
| Twitter, typed | +2.7% [+2.7 .. +3.9] |
| Twitter 16KB, typed | +2.3% |
| GitHub events, typed | +2.1% |
| Qwen 3 structured response, typed | +1.6% |
| Twitter escaped, typed | +1.4% |
| Twitter spaced, typed | +1.3% |
| GitHub events, raw | -2.2% [-2.4 .. 0.0] |
| Qwen 3 structured response, raw | -2.3% [-2.3 .. 0.0] |
| Canada 16KB, typed | -1.7% [-1.7 .. +0.2] |
| GSoC 2018 16KB, typed | -1.3% |
| Twitter escaped byte by byte, raw | +9.1% |

Raw rows never skip; their kernel is unchanged.

### Rejected: the same load in the structural classifier

*Recorded 2026-11-10.*

The kernel alone, ns per block:

| Variant | Throughput | Dependent |
| --- | ---: | ---: |
| four loads, `movemask4` (base) | 9.99 | 15.77 |
| `ld4` + shift-insert | 8.57 | 16.86 |
| four loads, eight `uzp`, shift-insert | 8.89 | 17.40 |
| four loads, pairs sharing the last `addp` | 9.80 | 16.93 |
| `addp` for the backslash and quote masks, `ld4` for the rest | 9.22 | 16.30 |
| the same with whitespace on plain loads too | 9.30 | 15.11 |
| an opaque barrier keeping `cmtst` + `and` | 9.18 (against 9.44) | equal |

From the load to the quote mask to the next address: 25.4 cycles with `addp`, 30.1 with `ld4` and
shift-insert, 26.6 with plain loads and shift-insert, 29.7 with `ld4` and `addp`. The block walk
re-anchors on tokens and waits on `starts`. With `ld4` + shift-insert in both classifiers, against
the skip change alone: raw Twitter -4.8% [-5.3 .. -4.6], Twitter 16KB -4.7%, CITM -4.3%, GitHub
-4.3%, Twitter spaced -3.4%, GSoC -2.8%, Fast Pretty printed -4.9%; typed CITM +1.4%, Twitter full
+0.9%, Twitter spaced +0.6%, Twitter +0.2%. The structural classifier keeps plain loads, and its
comment says why.

## Landed: a frameless `PartialSink.key`, string opens constructed in place, mid-size template copies through one witness call

*Recorded 2026-11-10.*

Three changes on the typed layer's key and open paths.

- **`key`.** It saved six register pairs per key (236 instructions): the table scan called
  `streamFieldTailMatches` from inside its loop and kept nine values live across the call. The scan
  (`matchTableKey`) now stops at the first entry whose first word and length match; a key of at
  most a word is stored there, and a longer one tail-calls `matchTableKeyTail` (linear and indexed
  forms), a leaf with the tail compare inline. The dictionary and closure arms are tail-called
  helpers (`dictionaryKey`, `closureKey`). `key` is frameless, 116 instructions, and
  `@inline(never)`: at that size the walk inlined it, `consumeStructuralBlocks<PartialSink>` grew
  1383 → 1550 instructions and `consumeStructuralRun` 1919 → 1973, and typed Twitter, GitHub and
  Qwen structured lost 2.0–3.7%.
- **String element and dictionary-value opens.** `_openElement(_:)` drained the closed element,
  re-marked the box `nil`, then assigned over it, destroying that `nil` out of line through the
  optional's metadata (`getEnumTagSinglePayload` and a mangled-name lookup) per element.
  `StreamString` and `StreamString?` elements open with `_openElement(constructing:)` and the
  dictionary string routes with `_openValue(forKey:constructingSome:)`. The destroy is left only on
  an array's first open.
- **Template copies of 128 to 1024 bytes.** `_streamCopyInitialize` copies through `_streamCopyOut`,
  an unspecialised function (`@_semantics("optimize.sil.specialize.generic.never")`) that is six
  instructions: a tail call into `T`'s `initializeWithCopy` witness writing the indirect result. The
  caller moves the result into the slot with one `memcpy`. `initialize(from:count:)` reached the same
  witness through `swift_arrayInitWithCopy` and a type-descriptor lookup. Above 1024 bytes the runtime
  path stays; Embedded Swift keeps it throughout.

### Measured

*Recorded 2026-11-10.*

Typed rows, 3 rounds, median p0. v1c is the frameless `key` without `@inline(never)`, v2 adds the
uncapped copy-out, v3 the constructed opens, v4 `@inline(never)` on `key`, v5 the 1024-byte cap
(landed).

| Step | Effect |
| --- | --- |
| base → v1c (load about 4) | Twitter -2%, GitHub -2.6%, Qwen structured -3.7%, GSoC -1.1%, CITM +1.2% |
| v1c → v2 | LLM +1.0%, Qwen edit +1.7%, Qwen structured +1.0%, Twitter spaced +1.0%, CITM +0.5%, Twitter +0.4%, Twitter full -3.8% |
| v2 → v3 | Qwen structured +2.4% .. +3.2%, Dictionary 128 +0.6% .. +1.0%, Qwen edit +0.4% .. +1.2%, rest flat |
| v3 → v4 | Twitter +3.2%, Twitter escaped +3.1%, Twitter spaced +3.1%, GitHub +3.7%, Qwen structured +3.7%, Qwen edit +2.3% .. +4.2%, Twitter full +2.2%, GSoC +0.2% .. +1.4%, CITM 0 |
| v4 → v5 | Twitter full +4.6% .. +5.2%; against uncapped, Qwen edit -1.6% .. +0.4%, LLM -0.5% .. -0.9% |

Twitter full's partials are 11,376 B (`TweetFull`), 5,688 (`RetweetedStatusFull`), 2,302
(`UserFull`), 2,172 (`Entities`) and 1,168 (`Media`). Attribution in one order (frameless `key`,
then constructed opens, then the copy): `key` alone Twitter +1.0%, Twitter escaped +1.0%, Twitter
spaced +1.1%, CITM +1.3%, Qwen structured +1.6%, Qwen edit +2.4%, LLM +1.0%, Twitter full +0.7%;
the opens on top Twitter escaped -2.7%, Qwen edit -3.6%, GSoC -1.0%, LLM -0.9%; the copy on top
recovered them (Twitter escaped +3.1%, Qwen edit +5.2%). In the other order the opens read Qwen
structured +2.7%, Qwen edit +0.8%, Twitter escaped +0.3%. Twitter escaped has no string arrays, so
the per-commit numbers look like placement; the set is what was measured.

### Rejected: `key` with a frame, or inlined into the walk

*Recorded 2026-11-10.*

v1a outlined only the dictionary and closure arms: still six pairs, Twitter -2.5% .. -3% in the
clean rounds. v1b sent keys longer than a word to an outlined copy of the old match: `key`
frameless, Twitter -1.0% [-1.4 .. -0.9], Qwen structured +1.5%. In v1a and v1c the walk inlined
`key`.

### Rejected: an unspecialised `initialize(to:)` helper

*Recorded 2026-11-10.*

Rejected on the disassembly, not measured. `slot.initialize(to: template.pointee)` in an
unspecialised helper stages the value (an alloca, a witness copy into it, a call to the standard
library's `initialize(to:)`, which is a witness take); without the semantics attribute
cross-module optimisation specialises it in the client, which is two staged `memcpy`s and an
outlined copy again; `initialize(repeating:count: 1)` is a witness copy to a temporary, a call and a
destroy.

### Measured: the gate

*Recorded 2026-11-10.*

The three changes against 9e1e98dc, aligned, 3 rounds, load about 4:

| Row | Change |
| --- | ---: |
| Qwen 3 structured response, typed | +4.3% |
| Qwen 3 workspace edit, typed | +4.2% [+2.1 .. +4.4] |
| GitHub events, typed | +2.0% |
| Twitter, typed bulk / 16KB | +1.7% / +1.4% |
| Twitter spaced, typed | +1.7% |
| CITM catalog, typed bulk / 16KB | +1.6% / +1.7% |
| LLM message, typed bulk / 16KB | +0.9% / +1.5% |
| Twitter escaped, typed | +1.1% |
| Twitter full, bulk / 16KB | +0.9% / +1.1% |
| GSoC 2018, typed bulk / 16KB | -0.5% [-1.0 .. -0.3] / +0.2% |
| Canada, Mesh, typed | 0 |
| LLM message, raw bulk / 16KB | -0.7% / -0.6% |
| Twitter escaped byte by byte, raw | +8.9% |

The raw code is unchanged.

## Landed: typed array numbers and SIMD lanes finish in a frameless `PartialSink.number`

*Recorded 2026-11-10.*

Census: Canada's 111,126 numbers are 101,338 past Clinger's tier (91%), 9,742 exact and 46
integers, with 17,775 transitions between those classes; Mesh's 73,014 are 40,614
integers and 32,400 exact, none past Clinger. `number` saved twelve registers (342 instructions)
for every `[Double]` / `[Int]` element and SIMD lane because the object-table arm was inlined into
it, and each `Double` went through two more frames, the generic initializer and an outlined
Eisel–Lemire.

- **A frameless `number`.** The three homogeneous routes finish with no call when the token
  converts on the exact tier (`streamParseDoubleExact`, `streamParseIntExact`) and the slot is
  ready: `StreamArray.appendClosedIfReady` (no open element, room in a tail already proved unique)
  or a lane inside the arity. Every miss tail-calls the outlined full path
  (`appendHomogeneousDouble` / `Int`, `storeSIMDDoubleLane`), the typed slots tail-call
  `applyKnownNumber`, and the object and closure routes tail-call `numberRouted`.
  `streamEiselLemire` is forced inline, so the full paths hold the kernel in their own frame.
  `number` was then 128 instructions and saved no registers; a `[Double]` hit is about 40
  instructions ending in `ret`. A first version that outlined only the default arm kept five pairs: any call in
  the function keeps the frame. It was not measured.
- **SIMD elements open and close without a call.** `beginArray` opens a non-optional
  `SIMD2/3/4<Double>` element itself when nothing needs a call
  (`openSIMDDoubleElementIfReady`: `StreamArray.openElementIfReady`, the frame pushed inline, the
  schema from the parent's element schema so the global's lazy accessor stays off the path). The
  full open (`openKnownSIMDDoubleElement`) is tail-called and pushes through `pushSIMDDoubleFrame`,
  with the route word and cursor written as constants. `endArray` closes a lane frame with the
  arity from the route and the pop inline, framelessly; anything else tail-calls `endArrayRouted`.
- **Lanes ask Eisel–Lemire first.** In the profile of the two changes above, the hottest instruction
  in `number` (4.6% of typed Canada's samples) followed Clinger's `<= 2^53` branch: 9% of Canada's
  coordinates are exact at random positions. A lane now tail-calls `storeSIMDDoubleLaneByKernel`,
  which converts with `streamParseDoubleKernel` (`@_transparent`; as `@inline(__always)` it stayed a
  call) and stores with no frame; a decline or an arity overflow tail-calls the full lane path.
  Every tier is correctly rounded, so values are unchanged. Lanes that are short exact decimals
  (Mesh's influences) now pay the kernel instead of an `fdiv`.

In typed Canada the sink's share went from 31.1% (`number` 4.4, the initializer 7.4, Eisel–Lemire
10.5, `openKnownSIMDDoubleElement` 3.5, `endArray` 2.9, `pushFrame` 2.4) to 26.8%
(`storeSIMDDoubleLane` 12.4, `number` 8.5, `beginArray` 3.6, `endArray` 2.3) before the third
change. `HomogeneousNumberRouteTests` pins the routes' values and refusals at every chunk size; the
float differential pins `streamParseDoubleInline` to the initializer on both corpora, the edge
tokens and 20,000 seeded random decimals, and the kernel alone on every token.

### Measured

*Recorded 2026-11-10.*

Typed rows against 9e1e98dc, aligned, 5 rounds, load 4–6. v6 is the frameless `number` and the
SIMD opens; v8 adds the lanes' Eisel–Lemire first. Both include the count-store change below.

| Row | v6 | v8 | v8 against v6 |
| --- | ---: | ---: | ---: |
| Canada, bulk / 16KB | +4.9% / +4.8% | +12.0% / +11.8% | +6.7% / +6.7% |
| Mesh, bulk / 16KB | +7.2% / +7.2% | +6.3% / +6.2% | -0.8% / -1.0% |
| Separators numbers (two rows) | +13.3% / +15.3% | +12.3% / +13.6% | -0.9% / -1.5% |
| CITM catalog | -0.3% | -0.8% | -0.5% |
| Twitter | +0.3% | -0.1% | -0.4% |
| GitHub events | -0.3% | -0.8% | |
| Fixed array composite | -1.1% | -1.6% | |

Every round had the same sign in the v8-against-v6 column. The Eisel–Lemire-first step trades
Canada +6.7% for Mesh -0.8%, and was kept.

### Rejected: one count store in `StreamArray.advance`

*Recorded 2026-11-10.*

`advance()` skipped the block header's count store for POD elements, with a `sealedCount` for the
readers of sealed blocks. v6 against v6 without it, 5 rounds: Canada -0.6%, Mesh +0.2%, Separators
numbers -0.6% / -0.8%, Fixed array +0.5% / +1.1%. A wash, and it broke a white-box test
(`StreamArrayTests`, "Appending detaches a shared tail").

### Measured: the gate

*Recorded 2026-11-10.*

The landed three against 9e1e98dc, aligned, 3 rounds, load 3–9, typed rows:

| Row | Change |
| --- | ---: |
| Canada, bulk / 16KB | +12.2% / +12.1% |
| Canada streamInitialValue | +12.2% |
| Separators numbers | +12.9% .. +14.8% |
| Mesh, bulk / 16KB | +5.9% / +5.8% |
| Mesh dynamic influences | +3.2% |
| Mesh capacity hint | +2.9% |
| Twitter full | +1.4% |
| Twitter spaced | +1.0% |
| Canada dynamic coordinates / capacity hint | ~0 |
| CITM catalog, bulk / 16KB | -0.9% / -0.8% (every round) |
| Fixed array composite | -1.5% (every round) |
| Qwen 3 structured response | -0.4% (mixed) |
| Every raw row | 0.0% ± 0.3% |

Canada's dynamic rows parse `[[[Double]]]`, whose pairs miss the fast path.

## Landed: runs of three-byte `\u` escapes decoded four at a time in the unescape kernel

*Recorded 2026-11-10.*

The kernel alone over every escaped tail took 166.5 µs on Twitter escaped (52.7 ns a block, 5.2 ns
a `\u`), against 169.5 on LLM message and 220 on GSoC. 85% of `twitterescaped`'s escapes are in runs
of eight or more three-byte scalars.

- `stream_parsing_unescape_bmp_run` (out of line, entered from the block walk when the bytes 6 and 18
  past the escape's backslash are backslashes too) checks the shape of four escapes with NEON and, when all four are
  three-byte non-surrogate scalars, writes their twelve UTF-8 bytes from two `tbl` gathers and two
  per-lane shifts (`stream_parsing_unescape_four_bmp`); then two more for a run's remainder. A run
  may continue past its block as far as the chunk's and the buffer's slack allow. It first turns
  away an escape whose digits, or the next one's, begin with `0` or `d`/`D`.
- A surrogate pair inside a block is decoded as two six-byte escapes, so a decode never edits the
  walk's escape mask. Taking twelve bytes made the walk clear the partner's bit with a `csel` on
  `taken`, which put the decode on the path to the next escape's position.
- The kernel keeps its own copy of the three UTF-8 tables; `EscapedTailBlockTests` holds them to the
  Swift ones through `stream_parsing_unescape_utf8_table`. Its callers, out-of-module sink
  specialisations, called three getters per entry.
- The run's branch is marked unlikely so LLVM saves the vector registers around the call rather
  than at every entry to the walk.

The kernel alone on Twitter escaped:

| Step | µs |
| --- | ---: |
| pairs as two escapes (v1) | 161.7 → 149.5 |
| four at a time, inline, constants hoisted into d8–d15 (v2) | 85 |
| the run out of line (v3) | 87.5 |
| the run past its block (v5; bounded to the block's slack, 85.2) | 70.2 |
| the two-escape remainder (v8) | 69.0–70.7 → 62.9–65.8 |

On `Fast Unicode escaped string` (two-byte scalars and surrogate pairs) the kernel alone took 4.9 µs
before this, 13.6 with the shape check unguarded and 8.8 with the lead-digit test. Twelve mutations
of the shape check, the pair rules, the run advance and the remainder were each caught by the new
tests.

### Measured: the gate

*Recorded 2026-11-10.*

Against 9e1e98dc plus the `\u` run loop, aligned, 3 rounds, quiet machine: Twitter escaped bulk
+19.3% [+19.2 .. +20.6] raw, +12.6% [+12.5 .. +12.7] typed; byte by byte +0.1% / 0.0%; the other
41 rows within -0.8% .. +1.2%.

### Rejected: UTF-8 validated in one pass at the kernel's exit

*Recorded 2026-11-10.*

Without validation the kernel took LLM 169.5 → 134.0 µs (validation is 21%) and GSoC 220 → 213.
`stream_parsing_utf8_validate_neon` over the source at the kernel's exit, when an accumulator saw a
high byte, in place of the per-block vectors: LLM 214.5 µs (+26%), GSoC 213.5, Twitter escaped
162.9. It runs about 5 ns per 64 bytes over every byte of a tail with any non-ASCII, and every LLM
tail has some; the per-block placement validates one vector a block. A post-pass over flagged
blocks (5,080 blocks × 4 vectors) was estimated at the same 35 µs and not built.
`__builtin_expect(validating > 0, 1)` was noise.

### Rejected: a branch-free walk decoding every escape

*Recorded 2026-11-10.*

Every escape decoded independently with a `csel` UTF-8 encode: Twitter escaped 336 µs (2× the
baseline), LLM 218. It is instruction-bound, and the baseline's branches predict on uniform text.

### Rejected: the lead-digit test at the call

*Recorded 2026-11-10.*

Without the test (v8), against 9e1e98dc: Fast Unicode escaped string -59.5% [-61.1 .. -59.5], every
escape entering the run and failing. With the test in the walk at the call (v10), against 9e1e98dc
plus the run loop: Twitter escaped +19.8% / +12.6%, LLM bulk -3.0% [-3.1 .. -2.9], typed -1.7%,
16KB -3.1% / -1.9%, Fast Escaped string -11.6% [-12.3 .. -11.6], GSoC -0.9%. The extra loads and
compares raised register pressure in a loop with a call, and the kernel spilled `wide` (the
validation state) with a store and a reload per validated block. The test moved inside
`stream_parsing_unescape_bmp_run`.

### Rejected: the run inline with opaque constants

*Recorded 2026-11-10.*

v11 inlined the run with its fourteen constants in a table behind a pointer made opaque by an empty
`asm`: the block loop was spill-free and the kernel alone as fast as the out-of-line run (also at
`-Os`, which SwiftPM uses for C). Raw Twitter escaped read +6.2% [+4.7 .. +6.3] against 9e1e98dc plus
the run loop where the out-of-line form read +20.8% [+20.3 .. +20.9] in the same rounds (1679 against
1916 MB/s). The cause was not identified.

### Measured: the typed second copy

*Recorded 2026-11-10.*

LLM's escaped tails have a median of 1,870 bytes, under the 4,096-byte buffer, so each value is
flushed once, whole. `memmove` is 6.2% of typed LLM: 1 MB copied at about 55 GB/s. Only decoding
into `StreamString`'s storage would remove it, which is the lend measured and rejected earlier. Not
built.

## Rejected: six reworks of the structural block walk

*Recorded 2026-11-10.*

Thirteen variants of `consumeStructuralBlocks` were built and none landed. The tests written for
them did (`StructuralBlockWalkTests`: strings crossing a block edge with every kind of byte at every
position on both sides, closing at every distance past the edge, and cut by the chunk anywhere).

In the baseline `FastCountingSink` walk (1,184 instructions) `state` is loaded from `[x3]` at 14
sites, `depth` through a pointer in a callee-saved register, and the container stack through a
stack slot holding its address. x19–x28 are all in use and six caller-saved values are reloaded
after every call. A control build of the baseline in the experiment's worktree had byte-identical
hot symbols and read 0.0% ± 0.2% on every row.

### Rejected: the walk's state in registers

*Recorded 2026-11-10.*

Four forms, all against 9e1e98dc, 3 rounds (v7a and v7b in a run with one round disturbed by
outside load):

| Form | Code | Result |
| --- | --- | --- |
| v1: `state`, `depth`, `containers` as locals, written back by `defer` | 1,184 → 1,328 instructions; `state` in a caller-saved register, rematerialised after calls; `depth` spilled around them | CITM -2.1% raw / -2.4% typed (every round), GitHub -1.0% / -1.2%, LLM -2.7% / -1.8%, GSoC raw -1.4%, Twitter raw -1.2% |
| v5: `state` alone as a local | | measured only in a run discarded for outside load |
| v7a: the fields read directly, no `inout` parameters | frame 0x160 → 0x120, stack loads 77 → 45 | -0.5% .. -1.8% on most rows (GitHub typed -1.4%, Twitter -1.4% / -0.9%, CITM raw -1.8%) |
| v7b: v7a with `state` in a callee-saved register | | raw -1% .. -2%, typed ±0.5% |

In the profile of v7b the sample cluster at `ldrb w8, [x3]` (10.4%) moved to the byte load before it:
it is the dispatch branch resolving, not the state load.

### Rejected: the string edge scan from the first backslash, the escape run off the masks

*Recorded 2026-11-10.*

For a string that does not close in its block, the scan starts at
`p + tzcnt(backslash & ~consumed)` (64 when there is none) seeded with the block's non-ASCII flag
(K2a), instead of at the opening quote. For a string with an escape in the block, the run up to the
first backslash is read off the mask with no scan (K2b). The pair measured positive; each half alone
did not. 5 rounds, load 2.5–5, median p0 [range] against 9e1e98dc:

| Row | K2a + K2b | K2a | K2b |
| --- | ---: | ---: | ---: |
| CITM, typed | +1.5% [+1.2 .. +1.7] | -1.6% [-1.8 .. -1.3] | -1.0% [-1.1 .. -0.8] |
| Twitter, typed | +0.8% [+0.6 .. +1.0] | -0.5% [-1.4 .. -0.4] | -0.7% [-1.0 .. -0.4] |
| Twitter spaced, typed | +1.3% [+1.2 .. +1.5] | -0.7% [-0.9 .. -0.3] | -0.5% [-0.7 .. -0.3] |
| Twitter full, typed | +1.0% [+0.7 .. +1.7] | -0.1% | -0.2% |
| GitHub, typed | +0.6% | -0.1% | -0.9% |
| CITM, raw | -0.7% | -2.2% [-2.2 .. -2.2] | -0.3% |
| Twitter, raw | -0.7% | -0.5% | -0.3% |
| Pretty printed - bulk | -3.6% [-4.3 .. -1.5] | -5.7% [-6.4 .. -2.9] | -0.8% |
| Twitter escaped - byte by byte | +8.7% [+8.6 .. +8.8] | 0.0% | +3.2% [+3.0 .. +3.3] |
| LLM - byte by byte, typed | -3.3% [-3.4 .. -3.2] | +0.2% | +0.2% |

CITM has no escapes and K2b touches only the escape arm, yet K2b alone moved typed CITM -1.0%. The
pair's typed gain is the code placement of that exact source, the best of thirteen variants, not the
mechanism; it was not expected to survive next to other changes in the module. The Pretty printed
loss follows K2a.

### Rejected: the quote decision off the mask

*Recorded 2026-11-10.*

`tbz` on the quote mask's bit, then the state compare, instead of a byte load. Built on K2 and the
mask advance below; 5 rounds, load 3–5, against 9e1e98dc: raw GitHub +4.0%, Twitter +2.6%; typed CITM
-1.9% [-2.7 .. -1.6], CITM 16KB -1.5%, Twitter -1.0%, Twitter escaped -0.9%, Twitter spaced -0.9%,
Twitter full -0.8%, GitHub -1.0%, every round. Its own share: raw +1.3% .. +1.9%, typed -0.6% ..
-2.6%.

### Rejected: the mask advanced before the emit

*Recorded 2026-11-10.*

For an in-block string or key, the mask is advanced past the token before the emit (a two-shift
`rest`), with no re-anchor branch. On v7b (v8b) against 9e1e98dc, 3 rounds with one disturbed by
outside load: GitHub +1.6% / +1.4%, CITM typed +1.7%, GSoC raw -1.2%, about +1.5% raw over v7b. On
the original calling convention with K2 (v10), 5 rounds: raw GitHub +2.7%, Twitter +0.7%; typed
CITM +0.7%, Twitter -0.4%, Twitter full -0.5%, LLM -1.9%, GSoC -0.4%. Its own share: raw +1.4% ..
+2%, typed about -1%.

### Rejected: the comma taken with an in-block string value

*Recorded 2026-11-10.*

On top of the quote decision (v12 over v11): typed +0.4% .. +1.3%, raw +0.6% .. +0.9%. In the
original loop shape with K2 (v13), 5 rounds: typed Twitter +1.2%, CITM +0.9%, raw CITM -2.9% (-2.2%
against K2 alone). The value's comma was rejected in the walk before
("Rejected: the value's comma, taken with the value in the block walk").

### Rejected: the stack that wins the raw rows

*Recorded 2026-11-10.*

v12 is K2, the mask advance, the quote decision and the comma together. Gate against 9e1e98dc, 3
rounds, load 3–6:

| Row | Raw | Typed |
| --- | ---: | ---: |
| GitHub events | +4.9% [+4.3 .. +5.1] | -0.2% |
| Twitter spaced | +4.0% | +0.4% |
| Twitter, bulk / 16KB | +3.1% / +3.1% | -0.7% / -0.3% |
| GSoC 2018, bulk / 16KB | +2.0% / +2.0% | 0.0% / -0.1% |
| Pretty printed users, bulk | +2.3% | |
| Separators literals indented | +2.7% | -1.4% [-3.2 .. -1.2] |
| CITM catalog, bulk / 16KB | +0.3% / +0.2% | -0.6% / -0.9% |
| Twitter full, bulk / 16KB | | -0.2% / +0.1% |
| Twitter escaped - byte by byte | +8.6% | +0.1% |

Typed rows decide; the walk's `PartialSink` copy is a different register allocation, and typed
Twitter spends 20% of its time in `consumeSkipBlocks`.

### Measured: byte-fed rows that moved without their code

*Recorded 2026-11-10.*

Raw Twitter escaped byte by byte read +8.6% to +9.1% in the walk gates (K2, v12), the skip
classifier's gate, the key and copy gate, and the `\u` loop measured on top of the kernel; Pretty
printed byte by byte +3.3% to +3.7%, typed LLM byte by byte -3.4%. Those rows never run the block
walk, and `parse`, `consumeStringRun` and `consumeStructuralRun` were opcode-identical. K2b alone puts
`parse`, `consumeStringRun`, `consumeStructuralRun` and `coalescedEscapedStringTail` at the same
addresses as the K2 pair and reads +3.2% / +0.2% where the pair reads +8.7% / -3.3%, so 128-byte
alignment of those functions does not explain it. The mechanism was not identified. Against the
session's start the row reads +0.3%.

## Measured: the whole session against where it started

*Recorded 2026-11-10.*

a266c77f against 5a61414f: every change logged from "Landed: the sink's array appends prove the tail
unique once per parse call" to here, and the chunk-cut number change (312c63d1). Aligned builds, 3
interleaved rounds, quiet machine (load 4–6), median p0 [per-round range]. The Mesh 16KB rows include
the chunk-cut change.

| Row | Change |
| --- | ---: |
| Real CITM catalog - 16KB chunks | +0.9% [+0.8 .. +0.9] |
| Real CITM catalog - 16KB chunks discarding | +28.2% [+28.0 .. +28.3] |
| Real CITM catalog - bulk | +0.9% [+0.8 .. +0.9] |
| Real CITM catalog - bulk discarding | +28.1% [+28.0 .. +29.4] |
| Real Canada - 16KB chunks | +13.5% [+13.5 .. +13.6] |
| Real Canada - 16KB chunks discarding | +20.0% [+19.9 .. +20.1] |
| Real Canada - bulk | +13.4% [+13.3 .. +13.4] |
| Real Canada - bulk discarding | +20.0% [+20.0 .. +20.1] |
| Real GSoC 2018 - 16KB chunks | +1.1% [+1.0 .. +1.3] |
| Real GSoC 2018 - 16KB chunks discarding | +10.1% [+9.9 .. +10.5] |
| Real GSoC 2018 - bulk | +0.1% [-0.1 .. +0.2] |
| Real GSoC 2018 - bulk discarding | +9.8% [+9.6 .. +9.9] |
| Real GitHub events - bulk | +1.4% [+1.2 .. +1.6] |
| Real GitHub events - bulk discarding | +20.2% [+17.7 .. +21.1] |
| Real LLM message - 16KB chunks | +44.2% [+43.7 .. +44.9] |
| Real LLM message - 16KB chunks discarding | +26.7% [+26.6 .. +27.0] |
| Real LLM message - bulk | +43.7% [+43.5 .. +43.7] |
| Real LLM message - bulk discarding | +27.5% [+27.4 .. +27.8] |
| Real LLM message - byte by byte | +0.1% [+0.1 .. +0.1] |
| Real LLM message - byte by byte discarding | -0.1% [-0.1 .. -0.0] |
| Real Mesh - 16KB chunks | +17.5% [+17.4 .. +17.7] |
| Real Mesh - 16KB chunks discarding | +42.9% [+42.9 .. +43.0] |
| Real Mesh - bulk | +0.8% [+0.8 .. +0.9] |
| Real Mesh - bulk discarding | +23.2% [+23.2 .. +23.3] |
| Real Qwen 3 structured response - bulk | +0.0% [+0.0 .. +3.2] |
| Real Qwen 3 structured response - bulk discarding | +17.4% [+17.0 .. +17.6] |
| Real Qwen 3 workspace edit tool call - bulk | +3.9% [+3.5 .. +4.3] |
| Real Qwen 3 workspace edit tool call - bulk discarding | +5.1% [+4.5 .. +5.2] |
| Real Twitter - 16KB chunks | +3.2% [+3.1 .. +3.4] |
| Real Twitter - 16KB chunks discarding | +9.9% [+9.8 .. +9.9] |
| Real Twitter - bulk | +3.1% [+3.0 .. +3.2] |
| Real Twitter - bulk discarding | +9.4% [+9.4 .. +9.7] |
| Real Twitter escaped - bulk | +42.4% [+40.7 .. +43.3] |
| Real Twitter escaped - bulk discarding | +26.3% [+26.3 .. +26.6] |
| Real Twitter escaped - byte by byte | +0.3% [+0.3 .. +0.4] |
| Real Twitter escaped - byte by byte discarding | +0.1% [+0.1 .. +0.2] |
| Real Twitter full - 16KB chunks discarding | +20.7% [+20.7 .. +20.7] |
| Real Twitter full - bulk discarding | +20.6% [+20.5 .. +20.7] |
| Real Twitter spaced - bulk | +5.1% [+4.8 .. +5.2] |
| Real Twitter spaced - bulk discarding | +10.2% [+10.1 .. +10.4] |

Best of the three rounds, bulk p0, MB/s, start → end:

| Payload | Raw | Typed |
| --- | ---: | ---: |
| CITM catalog | 2780 → 2805 | 911 → 1167 |
| Canada | 1160 → 1315 | 732 → 879 |
| GSoC 2018 | 4986 → 4983 | 1488 → 1635 |
| GitHub events | 2709 → 2747 | 1563 → 1892 |
| LLM message | 3779 → 5425 | 2713 → 3462 |
| Mesh | 988 → 996 | 675 → 831 |
| Qwen 3 structured response | 2253 → 2253 | 478 → 562 |
| Qwen 3 workspace edit tool call | 2125 → 2209 | 712 → 748 |
| Twitter | 2319 → 2389 | 2645 → 2897 |
| Twitter escaped | 1347 → 1908 | 1872 → 2365 |
| Twitter full | | 841 → 1013 |
| Twitter spaced | 1946 → 2042 | 2222 → 2449 |

## Landed: a one-shot `parse` driver, level with the hand-written stream

*Recorded 2026-11-14.*

`parse(_:from:)` on `Sequence<UInt8>`, sequences of chunks and both async forms returns the model:
a `PartialsStream` fed the whole input and finished with the consuming `finish()`, so nothing is
snapshotted and the final partial is moved into the conversion. Strict, like `finish()`: a missing
member throws `incompleteValue`, and parsing `T.Partial.self` keeps the gaps. The synchronous forms
are `@inlinable` for the reason `PartialsStream.init` is. New row: `Real <payload> - parse`.

On Twitter the `parse` row's measuring closure is the `bulk discarding` one instruction for
instruction (236 each, the same calls), except one `memcpy` of the moved partial emitted as
`memmove` and the store beside it reordered, both outside the parse loop.

### Measured

*Recorded 2026-11-14.*

x86 (i7-10710U), 3 passes, both rows in each pass, best-of-3 wall clock. Every row is within the
box's placement noise.

| Payload | bulk discarding p50 (µs) | parse p50 (µs) | Δp50 | Δp0 |
| --- | ---: | ---: | ---: | ---: |
| Twitter | 435.7 | 434.2 | −0.4% | +0.1% |
| Twitter escaped | 522.2 | 522.0 | −0.0% | +0.3% |
| Twitter spaced | 398.6 | 397.8 | −0.2% | −0.6% |
| Twitter full | 1156.1 | 1151.0 | −0.4% | −0.4% |
| Canada | 5636.1 | 5492.7 | −2.5% | +0.0% |
| CITM catalog | 2402.3 | 2414.6 | +0.5% | +0.4% |
| GSoC 2018 | 3143.7 | 3113.0 | −1.0% | −0.3% |
| GitHub events | 57.9 | 57.9 | −0.1% | +0.7% |
| LLM message | 740.9 | 742.9 | +0.3% | +0.2% |
| Mesh | 1681.4 | 1680.4 | −0.1% | −0.1% |
| Qwen 3 search tool call | 4.5 | 4.5 | +0.6% | +1.0% |
| Qwen 3 workspace edit tool call | 54.7 | 54.9 | +0.4% | +0.3% |
| Qwen 3 structured response | 30.8 | 30.7 | −0.4% | −0.2% |

## Landed: collection conversions, strategies that lift a strategy element-wise

*Recorded 2026-11-15.*

`@StreamParseableMember(completedConversion:)` converted only a member whose type was the
strategy's `Value`: `Array`, `Dictionary` and `Optional` ask their element *type* how to parse, so
a strategy attached to a member could not reach `[Date]`. `StreamArrayConversion`,
`StreamDictionaryConversion` and `StreamOptionalConversion` are strategies themselves, spelled on
the element's strategy through protocol-extension aliases that chain (`S.Optional.Array` is
`[S.Value?]`). Their `Source` stores each element as a `ConvertedPartial<Element>`, whose schema
converts it at its own closing token; the collection's conversion collects the cached values when
it closes. No new protocol, and no macro change: the attribute names the shape, the macro does not
read the member's type. One schema change: `ConvertedPartial` now hands a whole-value `null` to its
source (`Optional` sources accept it, every other source answers `.unsupported` as before), which
is what `.Optional` needs for a null element.

The total conversion keeps the member's default until the collection closes; the elements finished
so far are read from the partial's `source`. The aliases cost a name: inside a conforming type's own
body a bare `Array`, `Dictionary` or `Optional` without generic arguments names the alias.

### Measured

*Recorded 2026-11-15.*

The real-world models use no conversions. Of the 26,222 functions the two benchmark binaries share,
5 differ: four `ConvertedPartial.streamSchema` closures (the null forward) and `Bundle.module`'s
initialiser (the checkout path); every parser, sink and model function is instruction-identical
(RIP-relative and branch targets masked). The deltas are therefore placement, within the box's
recorded ±3–6% on identical code.

x86 (i7-10710U), 3 interleaved passes per build, best-of-3 wall clock, `bulk discarding` rows
(the `parse` rows read the same).

| Payload | before p50 (µs) | after p50 (µs) | Δp50 | Δp0 |
| --- | ---: | ---: | ---: | ---: |
| Twitter | 436.7 | 434.2 | −0.6% | −0.3% |
| Twitter escaped | 522.0 | 528.4 | +1.2% | +1.3% |
| Twitter spaced | 398.8 | 393.2 | −1.4% | −0.7% |
| Twitter full | 1152.0 | 1152.0 | +0.0% | −0.2% |
| Canada | 5484.5 | 5644.3 | +2.9% | +3.0% |
| CITM catalog | 2424.8 | 2433.0 | +0.3% | +1.0% |
| GSoC 2018 | 3127.3 | 3153.9 | +0.9% | +0.8% |
| GitHub events | 57.2 | 59.0 | +3.1% | +1.0% |
| LLM message | 741.4 | 750.1 | +1.2% | +0.6% |
| Mesh | 1681.4 | 1707.0 | +1.5% | +1.8% |
| Qwen 3 search tool call | 4.4 | 4.3 | −2.4% | −1.9% |
| Qwen 3 workspace edit tool call | 55.1 | 55.2 | +0.1% | +0.0% |
| Qwen 3 structured response | 30.9 | 30.9 | +0.0% | +0.3% |

## Landed: Foundation dates, URLs and UUIDs

*Recorded 2026-11-16.*

`Date` has no conformance: the corpus alone writes it three ways (ISO 8601 in github_events, Unix
milliseconds in citm_catalog, `Sun Aug 31 00:29:15 +0000 2014` in twitter). A member names its
spelling with a strategy instead, `ISO8601Date`, `UnixSecondsDate` or `UnixMillisecondsDate`, and
a collection of them with `.Array` / `.Dictionary` / `.Optional`. `ISO8601Date` is a hand-written
RFC 3339 reader over the source's inline bytes (fixed positions to the seconds, any number of
fractional digits kept to the nanosecond, `Z` or `±HH:MM`), proleptic Gregorian as RFC 3339
specifies; Foundation's `ISO8601FormatStyle` is Julian before 1582-10-15. A rejected timestamp
carries the byte offset of the first field that does not fit.

`URL` conforms with `Partial = ConvertedPartial<StreamURLConversion>` (text while streaming,
`URL(string:)` at the closing quote). `UUID` conforms with `StreamUUIDPartial`, sixteen bytes
decoded one hex digit at a time; a misplaced character fails the parse as it arrives, a short
string at its closing quote. The total conversions fall back to `about:blank` and the nil UUID.

A plain `URL` member exposed a routing gap: the macro routes a member by its partial's type, and
`ConvertedPartial` is a `StreamContainerPartial`, so its scalar string was rejected as a type
mismatch. Two `_streamFieldRoute` overloads on `ConvertedPartial` now classify it by its schema's
shape, as a `completedConversion:` member already was.

The Benchmarks package named only the `LifetimeView` trait, which drops the defaults, so nothing
under the `Foundation` trait was in the benchmark binary. It now names `Foundation` as well.

### Measured

*Recorded 2026-11-16.*

x86 (i7-10710U). Both builds with `Foundation` on. Of the 32,593 symbols the two binaries share,
the 35 whose bodies differ are schema construction, merged-function renames, registration
closures and address annotations; every function the real-world rows run is the same code, so the
deltas below are placement (`Qwen 3 search tool call` is a 4 µs document, the size the box swings
10–18% on identical code). 3 interleaved passes, best-of-3, `bulk discarding`.

| Payload | before p50 (µs) | after p50 (µs) | Δp50 | Δp0 |
| --- | ---: | ---: | ---: | ---: |
| Twitter | 436.0 | 441.6 | +1.3% | +0.6% |
| Twitter escaped | 528.9 | 520.2 | −1.6% | −1.9% |
| Twitter spaced | 396.8 | 400.6 | +1.0% | +0.7% |
| Twitter full | 1169.4 | 1151.0 | −1.6% | −1.2% |
| Canada | 5611.5 | 5492.7 | −2.1% | −2.2% |
| CITM catalog | 2498.6 | 2416.6 | −3.3% | −1.3% |
| GSoC 2018 | 3168.3 | 3141.6 | −0.8% | +0.2% |
| GitHub events | 57.7 | 58.8 | +1.9% | +1.6% |
| LLM message | 750.6 | 735.7 | −2.0% | −1.8% |
| Mesh | 1686.5 | 1679.4 | −0.4% | −0.2% |
| Qwen 3 search tool call | 4.3 | 4.8 | +10.7% | +9.3% |
| Qwen 3 workspace edit tool call | 55.0 | 55.1 | +0.1% | +1.0% |
| Qwen 3 structured response | 30.8 | 30.9 | +0.2% | +0.5% |

New rows, `Foundation 2000 …`: 2,000 values in one array member, parsed to the partial (every
conversion has run by then), beside the same document into the source type. Best-of-3 p50.

| Values | source type (µs) | converted (µs) | per value |
| --- | ---: | ---: | ---: |
| ISO 8601 timestamps | 90.6 (`StreamString`) | 3102.7 (`ISO8601Date.Array`) | +1.51 µs |
| … then `ISO8601FormatStyle` per string | | 3262.5 | +1.59 µs |
| Unix milliseconds | 51.3 (`Double`) | 2099.2 (`UnixMillisecondsDate.Array`) | +1.02 µs |
| URLs | 159.5 (`StreamString`) | 2506.8 (`[URL]`) | +1.17 µs |
| UUIDs | 99.2 (`StreamString`) | 463.9 (`[UUID]`) | +0.18 µs |

`UnixMillisecondsDate` is one division, so its microsecond is the collection path, not the
conversion: half the profile is `swift_getGenericMetadata`, under `ConvertedPartial.complete()`
and `StreamArrayConversion.convertToValue`, which run as unspecialised generic code because
`ConvertedPartial.streamSchema` is built in the core module rather than the client's.
`Real GitHub events Foundation - parse` (30 timestamps and ~120 URLs converted) is 207.1 µs
against 58.4 µs for `Real GitHub events Strings - parse`.

## Landed: `ConvertedPartial`'s schema is built in the client

*Recorded 2026-11-16.*

`ConvertedPartial.streamSchema` was a plain computed property of the core module, so its closures,
`complete()` with the strategy's `convertToValue`, and a collection strategy's collecting loop all
ran as unspecialised generic code: per element, `swift_getGenericMetadata` was half the profile of
a `[Date]`. The getter and everything its closures call are now `@inlinable`, as
`StreamArray.streamSchema` already is, so the closures are built in the client with `Strategy`
concrete. The stored properties moved under `@usableFromInline` underscored names behind public
read-only accessors, since an inlinable body cannot reach a `private(set)` setter.

### Measured

*Recorded 2026-11-16.*

x86 (i7-10710U), best-of-3 p50, parsed to the partial.

| Row | before (µs) | after (µs) | Δ |
| --- | ---: | ---: | ---: |
| `Foundation 2000 Unix ms - UnixMillisecondsDate` | 2099.2 | 134.1 | −93.6% |
| `Foundation 2000 ISO 8601 - ISO8601Date` | 3102.7 | 417.8 | −86.5% |
| `Foundation 2000 URLs - URL` | 2506.8 | 1732.6 | −30.9% |
| `Real GitHub events Foundation - parse` | 207.1 | 156.3 | −24.5% |
| `Foundation 2000 ISO 8601 - ISO8601FormatStyle` (for scale) | 3262.5 | 3270.7 | +0.3% |

Against their source types, a millisecond date now costs 42 ns over the `Double` (50.5 µs for
2,000) and an ISO 8601 timestamp 166 ns over the `StreamString` (86.4 µs), 7.8× less than
`ISO8601FormatStyle` on the same strings. A URL is still ~790 ns, most of it `URL(string:)`.

The real-world models use no conversions; the only bodies that changed in the code they run are
call sites whose callee LLVM merged in one build and not the other (one argument load more or
less). 3 interleaved passes, best-of-3, `bulk discarding`:

| Payload | before p50 (µs) | after p50 (µs) | Δp50 | Δp0 |
| --- | ---: | ---: | ---: | ---: |
| Twitter | 437.8 | 436.0 | −0.4% | −0.6% |
| Twitter escaped | 528.4 | 530.9 | +0.5% | +0.5% |
| Twitter spaced | 398.6 | 398.1 | −0.1% | −0.4% |
| Twitter full | 1164.3 | 1145.9 | −1.6% | −1.5% |
| Canada | 5627.9 | 5623.8 | −0.1% | −0.2% |
| CITM catalog | 2447.4 | 2408.4 | −1.6% | −0.9% |
| GSoC 2018 | 3158.0 | 3131.4 | −0.8% | −0.4% |
| GitHub events | 58.0 | 57.8 | −0.4% | −0.3% |
| LLM message | 752.1 | 748.0 | −0.5% | −0.7% |
| Mesh | 1685.5 | 1713.2 | +1.6% | +1.7% |
| Qwen 3 search tool call | 4.6 | 4.4 | −4.2% | −4.1% |
| Qwen 3 workspace edit tool call | 54.9 | 55.0 | +0.2% | −0.5% |
| Qwen 3 structured response | 30.3 | 31.0 | +2.4% | +2.2% |

## Landed: model conversions specialise in the client

*Recorded 2026-11-16.*

Converting a finished partial into the model (`parse(_:from:)`, `finish()`) cost ~470 ns per
array element, 16× the parse of the same 2,000 doubles. The macro-generated initialisers call
`_streamValue` and its siblings, which were `@inline(__always)` but not `@inlinable`, so across the
module boundary they were generic calls, and `Array`'s `init?(streamPartial:)` behind them ran
unspecialised; inside it, `StreamArray`'s `startIndex` / `endIndex` (and all of `StreamDictionary`'s
`Collection` members) were generic getters that fetched the array's metadata on every step. All of
these are `@inlinable` now, with the `Array`, `Dictionary`, `Optional`, `InlineArray` and `Tagged`
conversions and the converted-member helpers. Making only the conversions inlinable changed
nothing: the call into them was still generic.

New rows `Model 2000 …` parse one document to the partial and to the model; the gap is the
conversion. The real-world rows never convert (their models are partials).

### Measured

*Recorded 2026-11-16.*

x86 (i7-10710U), best-of-3 p50.

| Row | partial (µs) | model before (µs) | model after (µs) | conversion per element, after |
| --- | ---: | ---: | ---: | ---: |
| 2,000 `Double` | 60.1 | 992.8 | 92.4 | 16 ns |
| 2,000 `String` | 77.2 | 1210.4 | 198.7 | 61 ns |
| 2,000 `String: Int` | 252.3 | 1048.6 | 359.2 | 53 ns |
| 2,000 structs (`x`, `y`, `label`) | 364.0 | 1955.8 | 481.0 | 59 ns |

The real-world code differs only where LLVM merged a cold callee in one build and not the other
(an argument load). 3 interleaved passes, best-of-3, `bulk discarding`:

| Payload | before p50 (µs) | after p50 (µs) | Δp50 | Δp0 |
| --- | ---: | ---: | ---: | ---: |
| Twitter | 434.9 | 432.4 | −0.6% | −1.0% |
| Twitter escaped | 527.9 | 528.9 | +0.2% | +0.3% |
| Twitter spaced | 400.1 | 393.7 | −1.6% | −1.5% |
| Twitter full | 1168.4 | 1138.7 | −2.5% | −2.2% |
| Canada | 5611.5 | 5615.6 | +0.1% | +0.0% |
| CITM catalog | 2435.1 | 2416.6 | −0.8% | −0.8% |
| GSoC 2018 | 3237.9 | 3747.8 | +15.7% | −3.4% |
| GitHub events | 57.9 | 57.6 | −0.6% | −0.3% |
| LLM message | 752.1 | 758.3 | +0.8% | −0.3% |
| Mesh | 1685.5 | 1699.8 | +0.9% | +0.9% |
| Qwen 3 search tool call | 4.3 | 4.5 | +5.9% | +4.7% |
| Qwen 3 workspace edit tool call | 54.9 | 54.9 | +0.0% | −0.1% |
| Qwen 3 structured response | 30.8 | 30.4 | −1.3% | −1.1% |

GSoC 2018's p50 is bimodal per process (≈3.15 ms or ≈3.7–3.97 ms) while its p0 improved; the
after build drew the slow mode in all three passes. A control with unused pad functions of two
sizes in both trees (six binaries, three passes each) drew the slow mode for the unpadded *before*
build in two of three passes and for the after build in one, so the mode is not the change.

## Landed: a UUID string decodes eight characters per word

*Recorded 2026-11-16.*

`StreamUUIDPartial` took one character per call to `take(_:)`, a position switch and one dependent
shift per hex digit: ~185 ns a UUID over parsing the same string into a `StreamString`. When the
whole 36 characters arrive in one span from an empty partial, they now decode as SWAR words: four
hyphen compares, then each 8-character group (a 4-character group as a word whose upper half is
`'0'`s) is validated with two biased adds per range and packed to 32 bits with three shift-or-mask
steps. Anything it rejects goes through `take(_:)`, which finds and records the character. The fast
path is not gated on the closing quote: the parser hands that over as its own empty call.

### Measured

*Recorded 2026-11-16.*

x86 (i7-10710U), `Foundation 2000 UUIDs`, best-of-3 p50: `StreamString` 97.9 µs, `UUID` 446.5 →
154.6 µs. The whole-span path with a per-digit loop reached only 360.2 µs: the 32 dependent
shifts were the cost, not the dispatch.
A UUID now costs 28 ns over its string. The only function that differs from the previous build is
`StreamUUIDPartial.streamAppend` (67 → 353 instructions, the decode inlined); the real-world rows,
2 interleaved passes, read −1.5…+1.4% (Twitter −0.2%).

## Landed: UUID strings decode with NEON and AVX2

*Recorded 2026-11-16.*

The whole-string path now calls a vector kernel adapted from swift-uuidv7's `uuidv7_decode`, with
the SWAR words kept as the fallback for x86 without AVX2 and other architectures. arm64
(`stream_parsing_uuid_decode_neon`, inline in the header): three `tbl`s gather each byte's high and
low digit and the four hyphens, one four-register `tbl` over `c - '0'` converts and validates at
once, `sli` packs. x86 (`stream_parsing_uuid_decode_avx2`, out of line in `AVX2.c` behind
`streamHasAVX2`): one 32-byte load, the four hyphens checked and then replaced by the last four
digits (the tail broadcast as a 32-bit word puts byte `p % 4` on hyphen `p`), Muła's nibble-class
validation, an in-lane shuffle, `maddubs` (16, 1) and one 16-byte shuffle back to byte order; 39
instructions, branch-free but for the invalid exit. Its 24-byte result returns through memory.

A new test runs the vector kernel, the SWAR words and the per-character path on every byte value at
every position and on random UUIDs, and requires all three to agree with the strict RFC 9562 form.
`UUID(uuidString:)` is not the oracle: on Linux it is sscanf-like and accepts whitespace or a sign
inside a group (194 of those 9,216 inputs), which none of the three do. The NEON kernel is checked
the same way under `qemu-aarch64` (29,216 cases, a freestanding build); it was not timed on ARM.

### Measured

*Recorded 2026-11-16.*

x86 (i7-10710U), `Foundation 2000 UUIDs - UUID`, best-of-3 p50: SWAR 154.6 µs → AVX2 130.6 µs,
against 96.9 µs for the same strings into `StreamString`: 17 ns a UUID over its string (28 ns with
SWAR, ~185 ns before either). Against the previous build only `StreamUUIDPartial.streamAppend`
differs (and the new kernel); the real-world rows, 2 interleaved passes, read −1.3…+1.8% at p0
(Twitter +0.1%).

## Landed: the event batching adapter is removed

*Recorded 2026-11-18.*

`StreamEventBatchingSink`, `StreamEventBatchConsumer`, `StreamEventBatch` (with `replay(into:)`) and
`StreamEventRecord` are deleted. The adapter was what "The fusion series" left of batched delivery:
the parser has called a sink's per-token methods directly since then, nothing in the library used
the adapter, and neither a benchmark nor the documentation covered it. A sink that needs to hand
tokens across a thread, async or FFI boundary records them itself; that takes only
`StreamParseSink`.

The parser's `record` helper keeps its `kind` parameter as the internal `JSONParser.EventKind`,
with the cases, order and raw type of the record kind it replaces: two sites pass a kind chosen at
run time, so the values are part of their code. The disposition stays advisory.

Eight adapter tests, the record layout test and the adapter's commit test go with it. The
depth-overflow test that fed a `PartialSink` by hand moves to `PartialSinkDepthOverflowTests`.

### Measured

*Recorded 2026-11-18.*

x86 (i7-10710U). All 33,415 functions common to the benchmark binary before and after are
instruction-identical, and text is 16,436 bytes smaller. That moved the specialised
`consumeStructuralBlocks` copies by 1,296 bytes, which flips each one's offset within a 32-byte
line (0 ↔ 16). Best-of-3 p0, bulk discarding, against the build before; a pad is an unused function
linked ahead of the benchmark module:

| row | after | pad, 1 line | pad, 2 lines | pad, 3 lines |
| --- | ---: | ---: | ---: | ---: |
| 32-byte phase of the hot functions | flipped | flipped | as before | as before |
| Twitter | +2.5% | +2.5% | +0.3% | +0.9% |
| Twitter spaced | +2.3% | +2.1% | −0.1% | +0.5% |
| Canada | −3.1% | −2.3% | −0.6% | −1.4% |
| Mesh | −1.7% | −1.6% | −1.5% | −0.1% |
| CITM catalog | −0.6% | −0.9% | −0.3% | −0.6% |
| GSoC 2018 | −0.4% | −0.7% | −1.2% | −1.7% |
| LLM message | +0.9% | +2.0% | +0.5% | −0.1% |

Restoring the phase restores the Twitter and Canada times; the one-line pad leaves the phase and
both swings in place. Pads linked after the hot functions (three sizes) never changed the phase and
left Twitter at +1.6…+2.2%. On the Twitter row the build after takes 27% more DSB-to-MITE switch
penalty cycles (352M against 277M of 14.3G).

## Landed: single-shrn arm64 scanner movemask and GP-domain prefix non-ASCII

*Recorded 2026-12-12.*

On arm64, `streamStringRun`, `streamStringRunStaging`, `streamWhitespaceRunEnd` and
`streamWhitespaceRunEndInline` tested each 16-byte block with `umaxv.16b` + `fmov` + `tbnz` and,
on hit, ran `shrn.8b` + `fmov` a second time to locate the lane. All four now take
`stream_parsing_movemask_u8` once in the loop (`shrn.8b` + `fmov` + `cbnz`), reusing the GP word
for `rbit` + `clz` on hit.

In `streamStringRun` and `streamStringRunStaging`, the terminator class is now
`(chunk ^ 2) <= 0x20 || chunk == '\\'` (4 NEON ops against 5), and the hit path checks prefix
non-ASCII bytes in GP registers via `stream_parsing_high_movemask_u8` (`cmlt.16b #0` + `shrn.8b #4`
+ `fmov`) masked by `(mask &- 1) & ~mask`, removing the `lanes` constant vector and the
GP → NEON → GP round-trip (`dup`, `cmhi`, `and`, `orr`, `umaxv`, `fmov`).

### Measured

*Recorded 2026-12-12.*

Apple M1 Pro (arm64), 3 interleaved rounds, median p0 MB/s against HEAD (`88863b93`):

| Row | before | after | Δ |
| --- | ---: | ---: | ---: |
| Real Twitter escaped - bulk discarding | 2412 | **2507** | **+3.98%** |
| Real Twitter escaped - bulk | 1906 | **1951** | **+2.31%** |
| Real Twitter - bulk discarding | 2871 | **2923** | **+1.92%** |
| Real Twitter spaced - bulk discarding | 2443 | **2485** | **+1.76%** |
| Real Qwen 3 workspace edit tool call - bulk | 2191 | **2227** | **+1.64%** |
| Real GitHub events - bulk discarding | 1908 | **1939** | **+1.62%** |
| Real GSoC 2018 - bulk | 4989 | **5053** | **+1.28%** |
| Real Qwen 3 workspace edit tool call - bulk discarding | 778 | **786** | **+1.16%** |
| Real CITM catalog - bulk discarding | 1169 | **1179** | **+0.94%** |
| Real LLM message - bulk | 5405 | **5448** | **+0.80%** |
| Real Twitter spaced - bulk | 2039 | **2053** | **+0.69%** |
| Real GitHub events - bulk | 2732 | **2747** | **+0.55%** |
| Real LLM message - bulk discarding | 3500 | **3521** | **+0.54%** |
| Real GSoC 2018 - bulk discarding | 1667 | **1676** | **+0.42%** |
| Real Twitter - bulk | 2384 | 2385 | +0.04% |
| Real CITM catalog - bulk | 2804 | 2772 | −1.14% |
| Separators strings minified - typed | 488 | **502** | **+2.87%** |
| Separators strings minified - raw | 1468 | **1480** | **+0.82%** |

## Landed: code-based escape mask and pre-pmull string-interior check in the block classifiers

*Recorded 2026-12-12.*

`stream_parsing_find_escaped` in `StreamParsingShims.h` (used by both the NEON and AVX2 structural
and skip block classifiers) now uses simdjson's `code`-based subtraction mask
(`(((potential << 1) | odd_bits) - potential) ^ odd_bits`, returning `code | prev` since callers
only clear disjoint quote bits). On arm64 this cuts the escape chain on the critical path to
`pmull` from 11 GP instructions to 5 in `consumeStructuralBlocks` (where `prev_ends_odd == 0`) and
from 15 to 7 in `consumeSkipBlocks`.

Both `stream_parsing_classify_structural_block` and `stream_parsing_classify_skip_block` also test
`quote == 0 && in_string_carry == ~0ULL` ahead of `stream_parsing_prefix_xor(quote)` (equivalent
since `prefix_xor(0) == 0`). In `consumeStructuralBlocks`, which always supplies a zero carry,
LLVM previously could not fold `vmull_p64(0, ~0) == ~0` and kept a dead 3-instruction check and
branch per block; folding it away also kept `lo_table` and `hi_table` in `v27`/`v28`, removing an
`ldp` stack reload per 64-byte block. In `consumeSkipBlocks`, blocks entirely inside a skipped
string now bypass `fmov` + `pmull` + `fmov` + `eor`.

### Measured

*Recorded 2026-12-12.*

Apple M1 Pro (arm64), 3 interleaved rounds, median p0 MB/s. First table is incremental over the
single-`shrn` scanner change; second table is cumulative against HEAD (`88863b93`):

| Row (incremental over single-`shrn` scanners) | before | after | Δ |
| --- | ---: | ---: | ---: |
| Real Twitter - bulk | 2382 | **2455** | **+3.19%** |
| Real CITM catalog - bulk | 2773 | **2859** | **+3.14%** |
| Real Twitter spaced - bulk | 2054 | **2096** | **+2.04%** |
| Real GitHub events - bulk | 2747 | **2806** | **+1.81%** |
| Real GSoC 2018 - bulk | 5055 | **5123** | **+1.33%** |
| Real GSoC 2018 - bulk discarding | 1676 | **1682** | **+0.66%** |
| Real CITM catalog - bulk discarding | 1179 | **1183** | **+0.34%** |
| Real LLM message - bulk discarding | 3522 | **3533** | **+0.31%** |
| Real Twitter full - bulk discarding | 1026 | **1029** | **+0.29%** |
| Real Twitter - bulk discarding | 2926 | **2931** | **+0.17%** |
| Real Twitter escaped - bulk discarding | 2509 | **2512** | **+0.12%** |
| Real Twitter spaced - bulk discarding | 2485 | 2467 | −0.76% |

Cumulative 3-round interleaved gate (both landed changes against `88863b93`):

| Row (cumulative vs HEAD) | before | after | Δ |
| --- | ---: | ---: | ---: |
| Real Twitter escaped - bulk discarding | 2410 | **2508** | **+4.02%** |
| Real Twitter escaped - bulk | 1883 | **1946** | **+3.29%** |
| Real Twitter - bulk | 2383 | **2456** | **+3.06%** |
| Real Twitter - 16KB chunks | 2371 | **2443** | **+3.03%** |
| Real Qwen 3 workspace edit tool call - bulk | 2141 | **2200** | **+2.76%** |
| Real GitHub events - bulk | 2728 | **2761** | **+2.65%** |
| Real GSoC 2018 - bulk | 4989 | **5119** | **+2.61%** |
| Real Qwen 3 structured response - bulk discarding | 573 | **596** | **+2.58%** |
| Real Twitter spaced - bulk | 2004 | **2057** | **+2.40%** |
| Real Twitter - bulk discarding | 2861 | **2925** | **+2.34%** |
| Real Twitter escaped - byte by byte | 140 | **143** | **+2.14%** |
| Real Qwen 3 workspace edit tool call - bulk discarding | 773 | **789** | **+1.97%** |
| Real CITM catalog - bulk | 2804 | **2859** | **+1.96%** |
| Real CITM catalog - bulk discarding | 1167 | **1182** | **+1.29%** |
| Real Twitter spaced - bulk discarding | 2438 | **2462** | **+0.94%** |
| Real Twitter full - bulk discarding | 1021 | **1027** | **+0.88%** |
| Real GitHub events - bulk discarding | 1878 | **1899** | **+0.85%** |
| Real GSoC 2018 - bulk discarding | 1663 | **1678** | **+0.84%** |
| Real LLM message - bulk discarding | 3491 | **3522** | **+0.71%** |
| Real LLM message - bulk | 5403 | **5430** | **+0.50%** |
| Real Mesh - bulk / bulk discarding | 994 / 832 | 993 / 833 | −0.10% / +0.00% |
| Real Canada - bulk / bulk discarding | 1314 / 881 | 1308 / 871 | −0.46% / −1.02% |
| Real LLM message - byte by byte | 415 | 413 | −0.48% |

## Rejected: direct single-pass SWAR number parsing in `consumeStructural` and `fuseNumberRun`

*Recorded 2026-12-12.*

Replacing `streamNumberRunEnd` + `emitNumber` with a single-pass 8-byte SWAR parser (inline 1–7
digit fast path plus out-of-line `parseAndEmitNumber`, tested in five variants: unsigned inline
guard, full loop inlined into `fuseNumberRun`, zero-duplicate word handoff, branchless sign, and
single-`cbz` bitmask guard) was rejected.

Removing the separate 16-byte NEON `streamNumberRunEnd` pass won on 1–7 digit integers and on
17–19 byte tokens that took two NEON iterations (`Numbers small integers` +44.4%, `Numbers wide
exponent floats` +43.1%, `Numbers large integers` +18.5%, `Real Mesh` +10.0% raw / +14.1% typed,
`Real Canada` +4.6% raw / +8.1% typed in the first variant), and eliminated NEON spills in
`fuseNumberRun`. However, coupling `comma = end` to the full parse serialized Firestorm's reorder
buffer on `< 16`-byte float arrays (`Numbers floats` −7.4% to −20.1%, `Separators numbers` −15.0%
to −31.0% raw), where baseline's decoupled `streamNumberRunEnd` finds `end` in one NEON step and
overlaps iteration *k* + 1's scan with iteration *k*'s `emitGeneralNumber`. Inlining the full parse
into `fuseNumberRun` recovered typed `Separators numbers` (+14.6%) and `Separators number pairs`
(+10.7%) by removing 50/50 sign mispredictions, but grew the loop from 203 to 521 instructions,
spilled `x25` on exponents, and split the integer fast path into four taken branches (raw `Mesh`
−5.7%, `Numbers floats` −20.1%). Combining the inline guard into a single `cbz` still left
`Separators numbers` at −15.0% raw / −5.2% typed and `Numbers floats` at −18.7%.

| Row (Apple M1 Pro, p0 MB/s) | baseline | v1 (out-of-line general) | v2 (inlined in `fuseNumberRun`) | v5 (single-`cbz` guard) |
| --- | ---: | ---: | ---: | ---: |
| Real Canada - bulk / typed | 1314 / 881 | **1375 (+4.6%)** / **952 (+8.1%)** | 1295 (−1.5%) / 918 (+4.2%) | 1277 (−2.9%) / 888 (+0.7%) |
| Real Mesh - bulk / typed | 994 / 833 | **1093 (+10.0%)** / **950 (+14.1%)** | 937 (−5.7%) / 856 (+2.8%) | 977 (−1.7%) / 885 (+6.4%) |
| Numbers small integers - bulk | 459 | **663 (+44.4%)** | 505 (+9.8%) | **636 (+38.0%)** |
| Numbers large integers - bulk | 1916 | **2270 (+18.5%)** | 1910 (−0.1%) | — |
| Numbers wide exponent floats - bulk | 1514 | **2166 (+43.1%)** | 1912 (+26.3%) | — |
| Numbers floats - bulk | 787 | 729 (**−7.4%**) | 629 (**−20.1%**) | 640 (**−18.7%**) |
| Separators numbers minified - raw / typed | 1308 / 1032 | 903 (**−31.0%**) / 802 (**−22.3%**) | 1286 (−1.7%) / **1183 (+14.6%)** | 1113 (**−15.0%**) / 978 (**−5.2%**) |
| Separators number pairs spaced - raw / typed | 780 / 174 | 717 (−8.1%) / 178 (+3.5%) | **818 (+4.9%)** / **191 (+10.7%)** | 785 (+0.6%) / 188 (+8.1%) |

## Rejected: out-of-line `scanAndEmitNumber` and peeled first integer word in `emitGeneralNumber`

*Recorded 2026-12-12.*

Moving `consumeStructural`'s number arm out of line to `@inline(never) scanAndEmitNumber` (keeping
`fuseNumberRun`'s decoupled `streamNumberRunEnd` untouched) shrank `consumeStructuralRun` from
1,717 to 1,359 instructions (−12 stack accesses), and peeling the first 8-byte integer word in
`emitGeneralNumber` removed the `pow10` table load and `0 * pow10` multiply on `>= 8`-byte floats.
In the first build LLVM threaded `if i < to, base[i] == '-'` with the peeled length test, turning
baseline's branchless `cset`/`cinc` into a 50/50 mispredicted `b.ne` (`Separators numbers` −15.1%
raw / −13.5% typed). Forcing the sign branchless recovered `Separators numbers` (+1.6% raw / +9.7%
typed) and `Numbers floats` (+2.0%), but regressed typed `Real Mesh` by −8.8% (833 → 760 MB/s,
whose `< 8`-byte floats still took the unpeeled tail after `emitGeneralNumber` grew) and raw `Real
Canada` by −2.0% (an out-of-line call on every `x` coordinate), while `Twitter` was flat over the
landed scanner and block-classifier changes. Reverted.

| Row (incremental over landed changes, p0 MB/s) | before | threaded sign | branchless sign |
| --- | ---: | ---: | ---: |
| Separators numbers minified - raw / typed | 1308 / 1031 | 1111 (−15.1%) / 892 (−13.5%) | **1329 (+1.6%)** / **1130 (+9.7%)** |
| Separators number pairs spaced - raw / typed | 761 / 180 | 747 (−1.7%) / 181 (+1.7%) | **778 (+2.2%)** / **184 (+2.5%)** |
| Numbers floats - bulk | 780 | **819 (+3.8%)** | **796 (+2.0%)** |
| Real Canada - bulk / typed | 1308 / 872 | 1322 (+1.1%) / 886 (+1.6%) | 1282 (**−2.0%**) / 872 (+0.1%) |
| Real Mesh - bulk / typed | 993 / 833 | 1009 (+1.5%) / 813 (**−2.4%**) | 1004 (+1.1%) / 760 (**−8.8%**) |
| Real Twitter - bulk discarding | 2927 | 2949 (+0.7%) | 2926 (−0.1%) |
| Real Twitter escaped - bulk discarding | 2508 | 2487 (−0.9%) | 2496 (−0.5%) |

## Landed: `StreamValue`, a value whose shape the document decides

*Recorded 2026-12-12.*

`StreamValue` is a public enum that is its own `Partial`: `null`, `bool`, `int`, `double`, and
indirect `string(StreamString)`, `array(StreamArray<StreamValue>)` and
`object(StreamDictionary<StreamValue>)`. It parses as a root, as a `@StreamParseable` member
(plain, optional or initialised) and as the element of a typed array or dictionary. An integer
token that fits `Int` is `.int` and every other number is `.double`; a key whose value has not
arrived reads `.null`; a `null` written to a `StreamValue?` member is `nil`.

A schema has one static shape and an `indirect` payload has no address to point a frame at, so an
open container lives beside the value. `StreamValue`'s schema is a scalar with `isDynamicValue`
set, and the branch of `PartialSink.enterContainer` that recorded a type mismatch calls
`openDynamicContainer` for it: the container starts in a sink-owned cell under the ordinary
`StreamArray<StreamValue>` or `StreamDictionary<StreamValue>` schema, so every token inside takes
the routes those containers already take. `closeDynamicContainer` moves the cell into the value
when the container ends. `commit()` copies each container still open into its value
(`sealDynamicContainers`), and `resume()` drops those copies at the start of the next parse call
(`unsealDynamicContainers`) so the call appends in place. `resume()` is a new `StreamParseSink`
requirement with an empty default; the parser calls it from `deliverStringByte`, from the closure
of `parse(byte:into:)` and from the bulk `parse`.

Outside `StreamValue` the cost is one test of a sink word in `commit()` and one in `resume()` per
parse call. Bulk and 16 KB rows are level with the parent (Twitter −0.1%). The byte-fed typed rows
are 1.0…2.7% under it; a control build without the two tests puts 0…2.4% of that on the tests.
Where the tests sit and how they are laid out mattered more than their count: three earlier
placements cost those rows 3…11%.

Parsing into a `StreamValue` runs at 118…796 MB/s in bulk on the real documents, 2.4…13 times
`JSONSerialization` on the same bytes. Byte by byte it runs at about 2 MB/s: each call allocates
one box per open level, and re-boxes the open string.

The Embedded smoke test covers the literals and readers only. Parsing a number into a
`StreamValue` ends in the `strtod` fallback, which that SDK does not link.

### Measured

*Recorded 2026-12-12.*

x86 (i7-10710U), pinned-layout builds, not timed on ARM. Typed rows, discarding, 5 interleaved
passes, best p50 in payload MB/s and the change in time at p50 and p0:

| row | parent | after | p50 | p0 |
| --- | ---: | ---: | ---: | ---: |
| Twitter - bulk | 1485 | 1484 | −0.1% | −0.2% |
| Twitter - 16KB chunks | 1417 | 1424 | +0.5% | +1.2% |
| Twitter escaped - bulk | 1184 | 1181 | −0.2% | −0.6% |
| Twitter escaped - 16KB chunks | 1146 | 1138 | −0.6% | −0.7% |
| Twitter full - bulk | 557 | 557 | +0.0% | −0.4% |
| Twitter full - 16KB chunks | 537 | 539 | +0.3% | +0.2% |
| Canada - bulk | 432 | 433 | +0.1% | +0.1% |
| Canada - 16KB chunks | 431 | 431 | −0.1% | −0.0% |
| CITM catalog - bulk | 722 | 722 | +0.1% | +0.1% |
| CITM catalog - 16KB chunks | 707 | 708 | +0.2% | +0.0% |
| GSoC 2018 - bulk | 1077 | 1076 | −0.1% | −0.1% |
| GSoC 2018 - 16KB chunks | 1043 | 1044 | +0.1% | +0.2% |
| GitHub events - bulk | 1148 | 1147 | −0.1% | −0.2% |
| GitHub events - 16KB chunks | 1136 | 1122 | −1.4% | −1.3% |
| Mesh - bulk | 485 | 485 | +0.0% | −0.3% |
| Mesh - 16KB chunks | 482 | 483 | +0.3% | +0.7% |
| LLM message - bulk | 1457 | 1469 | +0.8% | +0.4% |
| LLM message - 16KB chunks | 1386 | 1396 | +0.7% | +0.5% |
| Qwen 3 search tool call - bulk | 152 | 147 | −1.1% | −2.6% |
| Qwen 3 structured response - bulk | 403 | 405 | +0.7% | +0.5% |
| LLM message - byte by byte | 84 | 82 | −2.3% | −2.3% |
| Twitter escaped - byte by byte | 77 | 75 | −2.7% | −2.7% |
| Qwen 3 search tool call - byte by byte | 59 | 58 | −1.6% | −1.2% |
| Qwen 3 structured response - byte by byte | 79 | 78 | −1.0% | −1.1% |

The byte-fed rows against a control: the same build without the test in `commit()` and with an
empty `resume()`, which leaves its `deliverStringByte` identical to the parent's. A separate
5-pass sweep, change in time at p50 against the parent:

| row, byte by byte | control | after | the two tests |
| --- | ---: | ---: | ---: |
| LLM message | −2.3% | −2.3% | 0.0% |
| Twitter escaped | −0.3% | −2.7% | −2.4% |
| Qwen 3 search tool call | +0.4% | −1.7% | −2.1% |
| Qwen 3 structured response | +0.2% | −1.1% | −1.3% |

The placements tried, same rows, p50 against the parent:

| build | LLM message | Twitter escaped | Qwen 3 search | Qwen 3 structured |
| --- | ---: | ---: | ---: | ---: |
| `commit()` not inlinable into the client (a private callee) | −10.7% | −9.1% | −5.1% | −8.9% |
| `commit()` inlinable, `resume()` called by the stream ahead of each byte | −8.3% | −9.1% | −6.6% | −3.8% |
| `resume()` called by the parser, tests unhinted | −3.6% | −10.4% | −3.4% | −3.8% |
| the same with `_slowPath` on both tests (landed) | −2.3% | −2.7% | −1.6% | −1.0% |

In the first, 23 call sites in the client called `commit()` where the parent has one. In the
second, the possible call in the inlined byte loop spilled its counters (139 → 153 instructions in
`streamDiscarding`). In the third, the write-back was laid out as the fall-through and the
ordinary call jumped around it.

Instructions, `PartialSink` specialisations in the benchmark binary, parent → after:
`deliverStringByte` 35 → 45 (three on the ordinary path: a `mov`, and `cmpq $0, 0x88(%rsi)` with
a `jne` that is not taken), the closure of `parse(byte:into:)` 270 → 300, bulk `parse` 283 → 311,
`finish` 142 → 151. In the core: `commit()` 5 → 9, `valueTarget()` 137 → 141, `enterContainer`
116 → 137 (a byte test of `isDynamicValue` on the mismatch branches and a tail call),
`finishCompletedValues` 93 → 114, `reset()` 43 → 49. `consumeStructuralBlocks`, the string, key
and number run consumers, `stringChunk`, `key`, `popFrame` and `endObject` are
instruction-identical. Core text grows 961,375 → 1,011,358 bytes.

`StreamValue` rows, discarding, best p50 of 2 passes in payload MB/s. `JSONSerialization` is
`jsonObject(with:)` over the same bytes, and the last column is the ratio of the two times:

| document | bulk | 16KB chunks | `parse` | `JSONSerialization` | bulk / `JSONSerialization` |
| --- | ---: | ---: | ---: | ---: | ---: |
| Twitter | 172 | 168 | 171 | 62 | 2.7× |
| Canada | 118 | 119 | 119 | 9 | 12× |
| CITM catalog | 200 | 197 | 199 | 54 | 3.7× |
| GSoC 2018 | 416 | 407 | 418 | 135 | 3.1× |
| GitHub events | 175 | 172 | 175 | 72 | 2.4× |
| LLM message | 796 | 749 | 795 | 136 | 5.8× |
| Mesh | 188 | 188 | 188 | 14 | 13× |
| Qwen 3 workspace edit tool call | 137 | 137 | 137 | 50 | 2.7× |

Byte by byte into a `StreamValue`:

| document | time | allocations | without `resume()` |
| --- | ---: | ---: | ---: |
| LLM message | 392 ms | 4,247K | 516 ms, 5,228K |
| Qwen 3 workspace edit tool call | 10.2 ms | 109K | 10.6 ms, 110K |

## Landed: x86 `pmovmskb`, lazy dynamic unseal, `StreamValue` leaf routes and `StreamDictionary` growth

*Recorded 2026-12-12.*

Four follow-up optimisations measured on x86 (i7-10710U, pinned-layout builds) against the initial
`StreamValue` pass above:

1. **Baseline SSE2 movemask (`stream_parsing_movemask_x86`).** On x86-64, Swift lowered `any(mask)`
   and `all(mask)` in `streamStringRun`, `streamStringRunStaging`, `streamStringRunNarrow`,
   `streamWhitespaceRunEnd`, `streamWhitespaceRunEndInline` and `streamNumberRunEndScalar` to stack
   spills and out-of-line `SIMD16<Int8>.min()` / `.max()` calls (SSE2 has no `pminsb`/`pmaxsb`).
   Replacing them and `streamVectorContainsNonASCII` with `__builtin_ia32_pmovmskb128` (one baseline
   SSE2 instruction) eliminates every out-of-line `SIMD16` min/max call and drops the prefix-mask
   blend in the string scanners. Standalone win on typed bulk rows: LLM message −18.1%, Twitter
   escaped −11.3%, GSoC −6.7%, Canada −5.4%, Twitter −4.4%, Mesh −4.3% (CITM +2.5% from loop
   alignment shift as `consumeStructuralBlocks` shrank 1,311 → 1,199 lines).
2. **Lazy dynamic unseal and compact `dynamicStorage` (removes `StreamParseSink.resume()`).** Open
   dynamic containers and an open chunked `StreamValue` string now share one lazily allocated
   `dynamicStorage` buffer (`DynamicContainerRecord` stack + container cells + one `StreamString`
   cell) instead of piggybacking on `completedValues`, and `dynamicState` encodes the count and
   open-string bit with its sign recording sealed (`< 0`) vs dirty (`> 0`). `commit()` seals only
   when `dynamicState > 0`; dynamic routes unseal lazily when `dynamicState < 0`. `resume()` is
   removed from `StreamParseSink` and all three `JSONParser` call sites, recovering the byte-fed
   typed rows and skipping seal/unseal on whitespace, key, number-digit and literal bytes in
   byte-fed `StreamValue` parses.
3. **`StreamValue` closed leaf routes and open string cell.** `_StreamLeafRoute` adds
   `.valueStreamValue`, `.arrayStreamValue` and `.dictionaryStreamValue`. Whole strings, numbers,
   booleans, nulls, keys and nested containers inside `StreamArray<StreamValue>` and
   `StreamDictionary<StreamValue>` bypass `resolveScalarTarget`, schema closures, `pending`
   round-trips (using `appendClosed` with `knownUniqueTail`), `_streamValueEmptyString`
   retain/release and `takeString`. Chunked/escaped `StreamValue` strings stream through the
   sink's `StreamString` cell via `homogeneousStringStorage` and box once on `stringEnd()` (empty
   strings reuse `_streamValueEmptyString`). Putting `.arrayStreamValue` in `PartialSink.number`
   cost typed Canada +2.0% and was kept in `numberRouted` instead so `PartialSink.number` stays
   instruction-identical.
4. **`StreamDictionary` growth, `knownUniqueTail` drain and short-key hash.** `StreamDictionary`
   reserves capacity 4 on its first entry (eliminating 1 → 2 → 4 reallocations on every object with
   3+ keys while empty objects still allocate nothing), adds `drainPending(knownUniqueTail:)` /
   `_openValue(..., knownUniqueTail:)` for `PartialSink`'s closed dictionary routes, and adds a
   `count <= 8` fast path in `streamHashBytes`.

### Measured

*Recorded 2026-12-12.*

x86 (i7-10710U), pinned-layout builds, 3 interleaved passes against the initial `StreamValue`
build (`base`). Best p50 in payload MB/s, wall-clock time Δ at p50 and p0, and total mallocs:

| row | base MB/s | after MB/s | p50 Δ | p0 Δ | mallocs |
| --- | ---: | ---: | ---: | ---: | ---: |
| Twitter StreamValue - bulk | 172 | 198 | −12.8% | −12.8% | 19K → 17K |
| Twitter StreamValue - 16KB | 168 | 194 | −13.1% | −13.2% | 19K → 17K |
| Canada StreamValue - bulk | 119 | 137 | −13.3% | −12.8% | 114K → 114K |
| Canada StreamValue - 16KB | 119 | 137 | −12.8% | −12.8% | 115K → 115K |
| CITM catalog StreamValue - bulk | 198 | 235 | −15.6% | −15.6% | 60K → 48K |
| CITM catalog StreamValue - 16KB | 197 | 231 | −14.7% | −14.9% | 61K → 49K |
| GSoC 2018 StreamValue - bulk | 419 | 513 | −18.3% | −18.4% | 47K → 39K |
| GSoC 2018 StreamValue - 16KB | 405 | 498 | −18.5% | −18.9% | 48K → 40K |
| GitHub events StreamValue - bulk | 174 | 212 | −17.9% | −17.6% | 2.0K → 1.7K |
| GitHub events StreamValue - 16KB | 173 | 207 | −16.5% | −16.8% | 2.0K → 1.7K |
| LLM message StreamValue - bulk | 795 | 1049 | −24.2% | −24.0% | 5.7K → 4.2K |
| LLM message StreamValue - 16KB | 752 | 982 | −23.4% | −23.5% | 6.1K → 4.6K |
| Mesh StreamValue - bulk | 188 | 254 | −25.7% | −25.7% | 9.5K → 9.5K |
| Mesh StreamValue - 16KB | 188 | 252 | −25.5% | −25.6% | 9.6K → 9.6K |
| Qwen 3 workspace edit StreamValue - bulk | 136 | 184 | −25.7% | −25.2% | 1,112 → 818 |
| LLM message StreamValue - byte by byte | 2 | 2 | −6.9% | −7.2% | 4.2M → 4.1M |
| Qwen 3 workspace edit StreamValue - byte by byte | 2 | 2 | −23.7% | −24.1% | 109K → 87K |
| Twitter - bulk | 1484 | 1523 | −2.5% | −2.6% | 132 → 132 |
| Twitter escaped - bulk | 1181 | 1332 | −11.3% | −11.1% | 125 → 125 |
| Twitter full - bulk | 550 | 567 | −3.0% | −3.4% | 1.1K → 1.1K |
| Canada - bulk | 433 | 467 | −7.3% | −7.2% | 1.4K → 1.4K |
| CITM catalog - bulk | 722 | 707 | +2.1% | +1.9% | 2.3K → 2.3K |
| GSoC 2018 - bulk | 1073 | 1144 | −6.2% | −6.3% | 8.6K → 8.6K |
| GitHub events - bulk | 1147 | 1158 | −1.0% | −1.3% | 80 → 80 |
| Mesh - bulk | 485 | 509 | −4.7% | −4.8% | 352 → 352 |
| LLM message - bulk | 1468 | 1801 | −18.5% | −18.4% | 593 → 593 |
| Qwen 3 search tool call - bulk | 151 | 160 | −5.8% | −6.5% | 23 → 23 |
| Qwen 3 structured response - bulk | 403 | 436 | −7.5% | −7.7% | 99 → 99 |
| LLM message - byte by byte | 82 | 82 | −0.8% | −0.8% | 2.1K → 2.1K |
| Twitter escaped - byte by byte | 75 | 76 | −1.7% | −1.6% | 125 → 125 |
| Qwen 3 search tool call - byte by byte | 58 | 59 | −1.3% | −1.4% | 23 → 23 |
| Qwen 3 structured response - byte by byte | 78 | 76 | +2.8% | +2.9% | 99 → 99 |

Assembly (`StreamParsingBenchmarks`, base → after): out-of-line `SIMD16<Int8>.min` / `.max` calls
drop to 0; `consumeStructuralBlocks` 1,311 → 1,199 objdump lines, `consumeStructuralRunBlocks`
1,150 → 1,080, `consumeStructuralRun` 1,092 → 1,015, `deliverStringByte` 45 → 38 instructions
(drops `%r15` spill and `unseal` cold path), `parse(byte:)` closure 319 → 303, `PartialSink.stringChunk`
106 → 92, `PartialSink.endObject` 54 → 45; `PartialSink.number`, `popFrame` and `commit` keep the
same line counts.

## Landed: arm64 `StreamValue` fast paths, hardware CRC-32C hashing, trivial block destruction and dictionary key ownership

*Recorded 2026-12-13.*

Follow-up arm64-focused optimisations measured on arm64 (M1 Pro, Swift 6.4.2) against the post-x86
`StreamValue` baseline (`95ca5a4e`, which also fixed a Swift 6.4.2 `-O` SIL `CopyPropagation` crash
in `openDynamicContainer` by passing raw `storage`/`schemaBits` instead of a by-value
`BorrowedFrame`):

1. **Empty container singletons, move-boxing strings and direct dynamic dispatch.**
   `_streamValueEmptyArray` and `_streamValueEmptyObject` reuse immortal boxes when closing or
   sealing empty `[]` / `{}` containers (eliminating 8,695 empty-array allocations in CITM and 746 in
   Twitter). Boxing whole strings uses `.string(consume string)`, replacing `outlined init with copy
   of StreamString` + `outlined destroy of StreamString` with 3 NEON `ldp`/`stp` pairs (dropping
   retains on GSoC 16K → 2,819, Twitter 8,692 → 5,139, GitHub 805 → 66, LLM 938 → 27).
   `assignDynamicValue` initializes directly when a destination holds `.null` (used across dynamic
   writes, `closeTopDynamicContainer`, and `sealDynamicState`); `storeDynamicDictionaryNull` skips
   writing fresh `.null` dictionary slots altogether; and `appendDynamicArrayScalar` /
   `storeDynamicDictionaryScalar` take `consuming StreamValue`. `DynamicContainerRecord` replaces
   `depth` (which emitted two 64-bit signed divisions by 24 per open/close) with `frameByteOffset`
   and saves/restores `savedKnownUniqueTail` (32-byte stride, cleared on `unsealDynamicState`) so
   nested containers stop invalidating the enclosing array's uniqueness proof. Under `#if arch(arm64)`,
   `PartialSink.endArray` tail-calls `closeTopDynamicContainer` directly, and `PartialSink.number`
   tail-calls a frameless `appendDynamicArrayNumberFast` (checking `tailBits == knownUniqueTail`
   before parsing so element 0 of a fresh array never parses twice, then trying exact `Int`, Clinger
   exact `Double`, and Eisel-Lemire) and `storeDynamicDictionaryNumber`.
2. **Hardware CRC-32C key hashing, `consuming String` keys and hash-only probe loops.**
   `stream_parsing_hash_bytes_arm64` hashes dictionary keys with dual-lane `__crc32cd`/`w`/`h`/`b`
   under `#if defined(__ARM_FEATURE_CRC32)` (no trailing 64-bit multiply). `StreamDictionary._openValue`
   guards `drainPending` on `pendingSlot >= 0`, skips probing when `entries.isEmpty`, inlines
   `streamHashBytes` in a non-capturing `Span` borrow ahead of the probe, outlines
   `_streamEntryKeyMatches` and `slotIndexed` (dropping the 579-instruction merged probe closure to
   48 instructions with zero `entries`/`table` retains), consumes the key `String` into `appendEntry`
   (eliminating one `swift_bridgeObjectRetain`/`Release` pair per key; Twitter retains 5,139 → 1,070,
   GitHub 66 → 18), and constructs short ASCII keys (`<= 15` bytes) through `_streamMakeKeyString`
   using `String(unsafeUninitializedCapacity:initializingUTF8With:)`.
3. **All-trivial `StreamBlock` destruction skip.** `StreamBlockHeader` packs `capacity: Int32` and
   `allTrivial: UInt32` into the existing 16-byte header. `StreamBlock.deinit` loads `allTrivial`
   directly at offset `0x1c` (avoiding `ManagedBuffer.firstElementAddress` and `swift_beginAccess`)
   and skips `swift_arrayDestroy` when all elements are trivial `StreamValue` scalars (`.null`,
   `.bool`, `.int`, `.double`), wired through `nextTrivialSlot` / `prepareTrivialSlot` for dynamic
   array scalars and `StreamDictionary.drainPending`.

Rejected along the way:
- Skipping `streamParseDoubleExact` before `streamParseDoubleKernel` in `appendDynamicArrayNumberFast`
  regressed Mesh `StreamValue` by +2.0%; keeping Clinger before Eisel-Lemire flipped Mesh to a win.
- Placing `.arrayStreamValue`/`.dictionaryStreamValue` ahead of the `.object` check in
  `PartialSink.string` or adding cases `>= 32` to `PartialSink.boolean`/`null` regressed typed
  GSoC (+2.5%), GitHub (+1.8%), Twitter full (+1.8%), and Twitter (+1.1%) by breaking `.object`
  fall-through and LLVM's 32-bit bitmask switch lowering; reverting those restored typed parity.
- Borrowing `self.table` inside `self.entries.withUnsafeBufferPointer` retained `table` on every
  indexed probe (+3,816 retains on Twitter); outlining `slotIndexed` on raw buffer pointers kept both
  borrows inline with zero retains.

### Measured

*Recorded 2026-12-13.*

arm64 (M1 Pro), 3 interleaved passes against the post-x86 `StreamValue` baseline (`base`, `95ca5a4e`).
Best p50 in payload MB/s, wall-clock time Δ at p50 and p0, total mallocs, and retains:

| row | base MB/s | after MB/s | p50 Δ | p0 Δ | mallocs | retains |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Twitter StreamValue - bulk | 252 | 284 | −11.1% | −11.1% | 17K → 16K | 8,692 → 1,070 |
| Twitter StreamValue - 16KB | 248 | 281 | −11.6% | −11.6% | 17K | 9,421 → 1,805 |
| Canada StreamValue - bulk | 182 | 204 | −11.3% | −10.6% | 114K | 1,477 → 1,473 |
| Canada StreamValue - 16KB | 180 | 202 | −11.2% | −10.5% | 115K | 5,023 → 4,957 |
| CITM catalog StreamValue - bulk | 290 | 329 | −11.9% | −11.9% | 48K → 39K | 1,661 → 8,715 |
| CITM catalog StreamValue - 16KB | 285 | 322 | −11.5% | −11.7% | 49K → 40K | 4,290 → 11K |
| GSoC 2018 StreamValue - bulk | 622 | 677 | −8.1% | −8.2% | 39K | 16K → 1,555 |
| GSoC 2018 StreamValue - 16KB | 606 | 657 | −7.8% | −7.7% | 40K | 19K → 4,444 |
| GitHub events StreamValue - bulk | 281 | 315 | −10.9% | −10.9% | 1,668 → 1,665 | 805 → 18 |
| GitHub events StreamValue - 16KB | 277 | 313 | −11.5% | −11.4% | 1,681 → 1,678 | 854 → 69 |
| LLM message StreamValue - bulk | 1604 | 1689 | −5.1% | −5.3% | 4,223 | 938 → 25 |
| LLM message StreamValue - 16KB | 1488 | 1564 | −4.8% | −4.9% | 4,593 | 1,909 → 996 |
| Mesh StreamValue - bulk | 375 | 439 | −14.5% | −14.6% | 9,451 → 9,450 | 2,170 → 2,171 |
| Mesh StreamValue - 16KB | 373 | 436 | −14.5% | −14.6% | 9,541 → 9,539 | 2,484 |
| Qwen 3 workspace edit StreamValue - bulk | 233 | 256 | −8.9% | −8.8% | 801 | 206 → 7 |
| Qwen 3 workspace edit StreamValue - 16KB | 231 | 254 | −8.9% | −9.0% | 806 | 225 → 26 |
| LLM message StreamValue - byte by byte | 2 | 2 | −2.4% | −2.6% | 4,125K | 14M |
| Qwen 3 workspace edit StreamValue - byte by byte | 2 | 2 | −2.7% | −1.8% | 87K | 331K → 330K |
| Twitter - bulk | 2823 | 2805 | +0.6% | +0.4% | 116 | 9 |
| Twitter escaped - bulk | 2403 | 2415 | −0.5% | −0.3% | 109 | 9 |
| Twitter full - bulk | 998 | 1005 | −0.6% | +0.7% | 1,129 | 55 |
| Canada - bulk | 872 | 875 | −0.3% | −0.3% | 1,375 | 344 |
| CITM catalog - bulk | 1150 | 1157 | −0.6% | +0.3% | 2,269 | 547 → 385 |
| GSoC 2018 - bulk | 1634 | 1588 | +2.9% | +3.3% | 8,563 | 4,125 |
| GitHub events - bulk | 1892 | 1847 | +2.4% | +1.7% | 64 | 11 |
| Mesh - bulk | 825 | 827 | −0.2% | −0.1% | 333 | 290 |
| LLM message - bulk | 3397 | 3435 | −1.1% | −0.0% | 577 | 26 |
| Qwen 3 search tool call - bulk | 276 | 282 | −3.7% | +0.0% | 7 | 6 |
| Qwen 3 structured response - bulk | 564 | 570 | −1.0% | −1.0% | 82 | 8 |
| LLM message - byte by byte | 124 | 124 | −0.2% | −0.1% | 2,069 | 973 |
| Twitter escaped - byte by byte | 103 | 103 | +0.5% | +0.0% | 109 | 9 |
| Qwen 3 search tool call - byte by byte | 103 | 103 | +0.0% | +0.0% | 7 | 6 |
| Qwen 3 structured response - byte by byte | 122 | 124 | −1.5% | +0.0% | 82 | 8 |

(CITM's retain count rises 1,661 → 8,715 because 8,695 empty `[]` arrays now copy the immortal
`_streamValueEmptyArray` singleton instead of calling `malloc` + `free`.)

`StreamValue` vs `JSONSerialization` on arm64 (M1 Pro, p50 payload MB/s):

| document | bulk | `parse` | `JSONSerialization` | bulk / `JSONSerialization` |
| --- | ---: | ---: | ---: | ---: |
| Twitter | 284 | 285 | 170 | 1.7× |
| Canada | 204 | 202 | 93 | 2.2× |
| CITM catalog | 329 | 329 | 283 | 1.2× |
| GSoC 2018 | 677 | 672 | 217 | 3.1× |
| GitHub events | 315 | 314 | 173 | 1.8× |
| LLM message | 1689 | 1690 | 143 | 11.8× |
| Mesh | 439 | 438 | 93 | 4.7× |
| Qwen 3 workspace edit | 256 | 248 | 146 | 1.8× |

Assembly (`StreamParsingBenchmarks`, arm64, base → after): `consumeStructuralBlocks` stays
instruction-identical (2,631 and 2,454 instructions), as do `PartialSink.string` (163),
`PartialSink.boolean` (131), and `PartialSink.null` (132). `PartialSink.number` grows 96 → 102 and
`PartialSink.endArray` 28 → 31 (both still frameless, 0 `bl` calls); `appendDynamicArrayNumberFast`
is 162 instructions with 0 `bl` calls; `storeDynamicDictionaryNull` is 23 instructions (1 cold
`bl`). `appendDynamicArrayString` drops 319 → 308 instructions (22 → 17 `bl`) and
`storeDynamicDictionaryString` 9 → 6 `bl`. `StreamBlock.deinit` is 21 → 24 instructions (one
`ldr w8, [x20, #0x1c]` + `cbnz` skips `swift_arrayDestroy`). `StreamDictionary<StreamValue>._openValue`
runs 11 inline `crc32c*` instructions (103 → 151 insns, 10 → 8 `bl`), `appendEntry` drops
99 → 97 instructions (10 → 9 `bl`, zero key retain), and `slotIndexed` replaces the 579-instruction
merged probe closure with 48 instructions (1 `bl`).

## Landed: a `StreamValue` array that has held only numbers widens its first block

*Recorded 2026-12-14.*

`StreamArray` gives a small trivial element a 2 KB block and every other element type 32 elements,
because a block of non-trivial elements is destroyed one element at a time. `StreamValue` is not
trivial, so an array of numbers inside one was built from 32-element blocks: Mesh's 300K numbers
were 9,450 allocations.

`prepareTrivialSlot` now widens instead of sealing when the first default block fills, nothing is
sealed yet (`blocks.isEmpty`, so the shift is still free to change) and the block's `allTrivial`
flag is still set. `blockShiftBits` moves to `trivialBlockShift` — the same 2 KB target, 128
elements for `StreamValue` — and the full tail is promoted into a block of that size. The test
runs once per array, on its 33rd element. An array whose first 32 elements include a string or a
container keeps 32-element blocks, and a later non-trivial element in a widened array clears
`allTrivial` on its own block as before.

### Measured

*Recorded 2026-12-14.*

arm64 (M1 Pro), 3 interleaved passes against `4b678254`. Median-of-rounds p50 in payload MB/s,
wall-clock time Δ at p50 and p0, total mallocs, and retains:

| row | before MB/s | after MB/s | p50 Δ | p0 Δ | mallocs | retains |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| CITM catalog StreamValue - 16KB | 309 | 309 | +0.1% | −0.0% | 40K | 11K |
| CITM catalog StreamValue - bulk | 315 | 316 | −0.3% | −0.0% | 39K | 8,715 |
| Canada StreamValue - 16KB | 189 | 190 | −0.8% | +0.0% | 115K | 4,957 |
| Canada StreamValue - bulk | 192 | 192 | +0.0% | +0.0% | 114K | 1,473 |
| GSoC 2018 StreamValue - 16KB | 625 | 620 | +0.9% | +0.5% | 40K | 4,444 |
| GSoC 2018 StreamValue - bulk | 647 | 642 | +0.9% | +0.4% | 39K | 1,555 |
| GitHub events StreamValue - 16KB | 297 | 294 | +1.0% | +1.1% | 1,678 | 69 |
| GitHub events StreamValue - bulk | 300 | 297 | +1.2% | +1.3% | 1,665 | 18 |
| LLM message StreamValue - 16KB | 1504 | 1501 | +0.2% | +0.1% | 4,593 | 996 |
| LLM message StreamValue - bulk | 1631 | 1621 | +0.6% | +0.3% | 4,223 | 25 |
| Mesh StreamValue - 16KB | 421 | 468 | −10.0% | −9.8% | 9,539 → 7,993 | 2,484 → 943 |
| Mesh StreamValue - bulk | 427 | 472 | −9.4% | −9.9% | 9,450 → 7,903 | 2,171 → 630 |
| Qwen 3 workspace edit StreamValue - 16KB | 245 | 241 | +1.6% | +0.4% | 806 | 26 |
| Qwen 3 workspace edit StreamValue - bulk | 247 | 242 | +2.0% | +0.4% | 801 | 7 |
| Twitter StreamValue - 16KB | 265 | 265 | +0.0% | +0.4% | 17K | 1,805 |
| Twitter StreamValue - bulk | 272 | 270 | +0.4% | +0.4% | 16K | 1,070 |
| LLM message StreamValue - byte by byte | 551,000,000 ns | 552,000,000 ns | +0.2% | −1.1% | 4.1M | 14M |
| Qwen 3 workspace edit StreamValue - byte by byte | 11,600,000 ns | 11,500,000 ns | −0.9% | +0.9% | 87K | 330K |
| CITM catalog - bulk | 1147 | 1145 | +0.2% | +0.0% | 2,269 | 385 |
| Canada - bulk | 857 | 857 | +0.0% | +0.0% | 1,375 | 344 |
| Canada dynamic coordinates - bulk | 260 | 262 | −0.9% | −1.1% | 58K | 1,474 |
| GSoC 2018 - bulk | 1551 | 1513 | +2.6% | +0.6% | 8,563 | 4,125 |
| GitHub events - bulk | 1832 | 1815 | +0.9% | +1.3% | 64 | 11 |
| LLM message - bulk | 3393 | 3395 | +0.0% | −0.0% | 577 | 26 |
| Mesh - bulk | 822 | 823 | −0.2% | −0.2% | 333 | 290 |
| Mesh dynamic influences - bulk | 576 | 577 | −0.2% | −0.2% | 4,019 | 374 |
| Qwen 3 structured response - bulk | 547 | 556 | −1.6% | −0.4% | 82 | 8 |
| Twitter - bulk | 2807 | 2805 | +0.1% | −0.1% | 116 | 9 |
| Twitter escaped - bulk | 2387 | 2393 | −0.3% | −0.0% | 109 | 9 |
| Twitter full - bulk | 991 | 986 | +0.5% | +0.7% | 1,129 | 55 |
| LLM message - byte by byte | 121 | 124 | −2.0% | −0.0% | 2,069 | 973 |
| Twitter escaped - byte by byte | 102 | 101 | +0.3% | −0.0% | 109 | 9 |

The rows other than Mesh `StreamValue` do not reach the widened branch (their arrays are short, or
hold objects); their movement, typed GSoC's +2.6% p50 / +0.6% p0 included, is not attributed.

Where the time goes after this, from a `sample` profile of a standalone driver looping each
document: 45–50% of every `StreamValue` row is `malloc`, `free` and reference counting, with tree
teardown alone 35–40%; sink dispatch is 5–7% on the object corpora and 15–23% on Canada and Mesh.
Canada's 114K allocations are two per coordinate pair — the `indirect` box and the array's block —
which is the representation (`indirect case array(StreamArray<StreamValue>)`) and not a sizing
choice.

Assembly (`StreamParsingBenchmarks`, arm64): `StreamArray<StreamValue>.prepareTrivialSlot` grows
92 → 119 instructions (11 → 12 `bl`); it is the out-of-line slow path of `nextTrivialSlot`, entered
once per block. `appendDynamicArrayNumberFast` is unchanged at 162 instructions and 0 `bl`.

## Landed: `StreamValue` objects adopt the key list of an earlier object

*Recorded 2026-12-14.*

A document repeats its object shapes: Twitter's statuses carry the same keys in the same order.
A `StreamValue` object built each one from nothing — a hash and a probe per key, a `String` per
key, an entry buffer per object and a slot table past eight keys.

1. **`StreamDictionary.entryCount`.** A dictionary's keys are the first `entryCount` entries of
   its `entries` buffer rather than all of it, so two dictionaries can hold one buffer by reference
   and differ in how much of it is theirs. Lookups, iteration, comparison and hashing read the
   prefix, and `slotIndexed` rejects a table position past it. The field follows `pendingSlot` and
   makes a `StreamDictionary<StreamValue>` 84 bytes where it was 80 (see the rejected move below).
2. **Adoption.** The sink's `dynamicStorage` carries 32 sets of two `StreamDictionaryShape`s (the
   `entries` and `table` buffers of an object that closed), indexed by the hash of an object's
   first key. An object whose first key matches a cached shape takes both buffers by reference,
   sets `entryCount` to 1 and reserves its value block at the shape's length (`reserveFirstTail`).
   Each later key is compared with the entry at `entryCount` (`_streamPredictedKeyMatches`: a
   length compare, then `streamKeyBytesEqual`'s overlapping loads), and a match is
   `entryCount += 1` — no hash, no probe, no `String`, no append.
3. **A key that is not the predicted one.** It first tries the set's other way (`switchShape`: that
   shape has this key at this position and the same keys before it). Otherwise the existing
   `_openValue` runs against the prefix, and its `appendEntry` finds `entryCount != entries.count`
   and copies the prefix out (`detachShape`) before appending. A shorter object needs nothing; its
   `entryCount` stops early. A repeated key resolves against the prefix and resumes prediction.
4. **Install.** `closeTopDynamicContainer` offers each non-empty object back (`_installShape`).
   Already way 0 is a pointer compare and a return; way 1 swaps to the front; an object that owns
   its whole list and has at most 128 keys displaces the older way. The cache survives `reset()`
   and is released in `deinit`.

A write through the public API to a dictionary that shares its list detaches first (`appendEntry`,
`reserveCapacity`), so sharing is not observable. Typed `[StreamValue]` and `[String: StreamValue]`
members share the same way, because their elements are built by the same routes.

Share of keys that take the predicted compare, by cache associativity (a census over each document,
32 sets):

| document | 1 way | 2 ways | 4 ways |
| --- | ---: | ---: | ---: |
| Twitter | 90.1% | 96.6% | 98.9% |
| CITM catalog | 98.7% | 98.7% | 98.7% |
| GSoC 2018 | 93.3% | 93.3% | 93.3% |
| GitHub events | 56.5% | 73.3% | 77.6% |
| LLM message | 79.3% | 98.8% | 98.8% |

### Measured

*Recorded 2026-12-14.*

arm64 (M1 Pro), 3 interleaved passes against the block-widening commit before it. Median-of-rounds
p50 in payload MB/s (ns where a row has no payload rate), wall-clock time Δ at p50 and p0, total
mallocs, and retains:

| row | before MB/s | after MB/s | p50 Δ | p0 Δ | mallocs | retains |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| CITM catalog StreamValue - 16KB | 306 | 409 | −25.0% | −23.7% | 40K → 27K | 11K → 33K |
| CITM catalog StreamValue - bulk | 315 | 421 | −25.1% | −24.1% | 39K → 27K | 8,715 → 31K |
| Canada StreamValue - 16KB | 190 | 191 | −0.8% | +0.0% | 115K | 4,957 → 4,965 |
| Canada StreamValue - bulk | 193 | 191 | +0.9% | +0.9% | 114K | 1,473 → 1,481 |
| GSoC 2018 StreamValue - 16KB | 622 | 766 | −18.8% | −18.9% | 40K → 32K | 4,444 → 12K |
| GSoC 2018 StreamValue - bulk | 639 | 796 | −19.7% | −19.4% | 39K → 31K | 1,555 → 9,139 |
| GitHub events StreamValue - 16KB | 290 | 340 | −14.6% | −13.5% | 1,678 → 1,427 | 69 → 606 |
| GitHub events StreamValue - bulk | 295 | 340 | −13.3% | −13.4% | 1,665 → 1,414 | 18 → 555 |
| LLM message StreamValue - 16KB | 1498 | 1538 | −2.6% | −2.1% | 4,593 → 4,139 | 996 → 3,169 |
| LLM message StreamValue - bulk | 1625 | 1660 | −2.1% | −2.2% | 4,223 → 3,769 | 25 → 2,198 |
| Mesh StreamValue - 16KB | 467 | 471 | −0.9% | +0.3% | 7,993 | 943 → 947 |
| Mesh StreamValue - bulk | 468 | 474 | −1.2% | +0.4% | 7,903 | 630 → 634 |
| Qwen 3 workspace edit StreamValue - 16KB | 239 | 310 | −22.5% | −22.6% | 806 → 616 | 26 → 224 |
| Qwen 3 workspace edit StreamValue - bulk | 241 | 315 | −23.3% | −23.2% | 801 → 611 | 7 → 205 |
| Twitter StreamValue - 16KB | 266 | 428 | −37.8% | −38.0% | 17K → 9,459 | 1,805 → 5,190 |
| Twitter StreamValue - bulk | 270 | 440 | −38.7% | −38.7% | 16K → 9,282 | 1,070 → 4,455 |
| LLM message StreamValue - byte by byte | 557,000,000 ns | 530,000,000 ns | −4.8% | +0.4% | 4.1M | 14M |
| Qwen 3 workspace edit StreamValue - byte by byte | 11,600,000 ns | 11,500,000 ns | −0.9% | +0.0% | 87K | 330K → 331K |
| CITM catalog - bulk | 1146 | 1159 | −1.1% | −0.7% | 2,269 | 385 |
| Canada - bulk | 858 | 870 | −1.4% | +0.2% | 1,375 | 344 |
| Canada dynamic coordinates - bulk | 263 | 267 | −1.5% | −0.5% | 58K | 1,474 |
| GSoC 2018 - bulk | 1549 | 1562 | −1.0% | −0.3% | 8,563 | 4,125 |
| GitHub events - bulk | 1802 | 1841 | −2.1% | −2.5% | 64 | 11 |
| LLM message - bulk | 3389 | 3331 | +1.8% | +2.0% | 577 | 26 |
| Mesh - bulk | 813 | 821 | −1.0% | +0.1% | 333 | 290 |
| Mesh dynamic influences - bulk | 570 | 579 | −1.5% | −0.3% | 4,019 | 374 |
| Qwen 3 structured response - bulk | 552 | 554 | −0.4% | −0.4% | 82 | 8 |
| Twitter - bulk | 2803 | 2811 | −0.3% | −0.5% | 116 | 9 |
| Twitter escaped - bulk | 2365 | 2367 | −0.1% | +0.1% | 109 | 9 |
| Twitter full - bulk | 985 | 995 | −1.0% | −1.1% | 1,129 | 55 |
| LLM message - byte by byte | 123 | 124 | −0.1% | +0.0% | 2,069 | 973 |
| Twitter escaped - byte by byte | 101 | 101 | −0.2% | +0.3% | 109 | 9 |
| Dictionary 128 keys - discarding | 34,847 ns | 33,983 ns | −2.5% | −0.9% | 15 | 258 |
| Dictionary 128 keys - keep all | 231,679 ns | 228,351 ns | −1.4% | −0.1% | 379 | 10K |
| Dictionary 128 keys - window 16 | 277,759 ns | 268,799 ns | −3.2% | −2.3% | 379 | 10K |
| Dictionary 128 long keys - discarding | 71,167 ns | 70,143 ns | −1.4% | +0.2% | 143 | 258 |
| Dictionary 32 keys - discarding | 9,503 ns | 9,375 ns | −1.3% | −0.4% | 11 | 66 |
| Dictionary 32 keys - keep all | 49,695 ns | 48,735 ns | −1.9% | −0.3% | 91 | 2,426 |
| Dictionary 32 keys - window 16 | 62,303 ns | 59,967 ns | −3.7% | −2.6% | 91 | 2,426 |
| Dictionary 512 keys - discarding | 139,775 ns | 136,063 ns | −2.7% | −0.8% | 21 | 1,027 |
| Dictionary 512 keys - keep all | 1,399,807 ns | 1,379,327 ns | −1.5% | +0.1% | 1,532 | 43K |
| Dictionary 512 keys - window 16 | 1,555,455 ns | 1,509,375 ns | −3.0% | −1.5% | 1,532 | 43K |
| Dictionary 8 keys - discarding | 3,043 ns | 2,875 ns | −5.5% | −1.6% | 6 | 18 |
| Dictionary 8 keys - keep all | 11,375 ns | 11,215 ns | −1.4% | −0.8% | 19 | 570 |
| Dictionary 8 keys - window 16 | 14,591 ns | 14,007 ns | −4.0% | −2.6% | 19 | 570 |
| Dictionary repeated long keys - span open value | 9,751 ns | 9,503 ns | −2.5% | −0.9% | 3 | 0 |
| Fast Dictionary - 64B chunks | 720 | 732 | +0.0% | −1.6% | 1 | 4 |
| Fast Dictionary - bulk | 1009 | 1032 | −2.0% | +0.0% | 1 | 4 |
| Layer Dictionary bulk - partial sink | 191 | 200 | −3.7% | −2.6% | 15 | 208 |
| Layer Dictionary bulk - stream | 192 | 197 | −2.9% | −3.0% | 15 | 204 |
| Leaf Dictionary Bool - bulk | 220 | 221 | −0.6% | +1.0% | 28 | 4,107 |
| Leaf Dictionary Double - bulk | 216 | 223 | −3.1% | −1.4% | 33 | 4,111 |
| Leaf Dictionary Optional Int - bulk | 175 | 183 | −4.1% | −4.2% | 42 | 4,119 |
| Leaf Dictionary String - bulk | 379 | 379 | +0.0% | −0.3% | 92 | 73 |
| String values Dictionary short - bulk | 379 | 379 | −0.2% | −0.1% | 92 | 73 |
| Fast Dictionary - byte by byte | 102 | 103 | −1.3% | −0.9% | 1 | 4 |

Retains rise by two per adoption (the `entries` and `table` buffers): Twitter 1,070 → 4,455 against
about 7K fewer allocations. The typed dictionary rows carry the new `entryCount` prefix on every lookup
and none is slower.

The steps, on a standalone driver looping each document (Twitter `StreamValue`, best MB/s, no
malloc interposer): 407 before; 617 with a one-way cache; 659 with the predicted compare inlined as
overlapping loads in place of the `String` comparison; 692 with two ways and `switchShape`. On the
same driver CITM goes 480 → 677, GSoC 1,008 → 1,283, GitHub events 469 → 568 and LLM message
2,233 → 2,367.

Assembly (`StreamParsingBenchmarks`, arm64, before → after): `PartialSink.key` is unchanged at 116
instructions and 0 `bl`. The predicted open is inlined into the `dictionaryKey` specialisation
(248 instructions, 17 `bl`); a predicted key runs about 45 of them plus the `drainPending` call,
with the `String` small/large discrimination inline and an 8–15 byte key compared by two loads, a
`cmp` and a `ccmp`. The fallback `_openValue` is 151 → 152 instructions (8 `bl`), `appendEntry`
97 → 107 (9 → 10 `bl`), `slotIndexed` 48 → 54 and `closeTopDynamicContainer` 178 → 185 (10 → 11
`bl`). New and out of line: `switchShape` 360 instructions (32 `bl`), `_installShape` 50 (4),
`detachShape` 49 (4), `reserveFirstTail` 44 (3), `_streamStoredKeysEqual` 89 (6).
`drainPending(knownUniqueTail:)` is unchanged at 116 instructions (7 `bl`).

The table measures the binary built before one last edit: the committed `_streamStoredKeysEqual`
compares the two keys' raw bytes through `withUnsafeBytes` where the measured one used
`MemoryLayout.offset(of:)`, which Embedded Swift does not have. It is reached from `switchShape`
only. The committed binary against `4b678254`, both changes together, 3 interleaved passes, p50
MB/s: Twitter `StreamValue` 272 → 441, CITM 316 → 415, GSoC 643 → 799, GitHub events 297 → 338,
Qwen workspace edit 243 → 314, LLM message 1,630 → 1,679, Mesh 425 → 468. The fourteen typed
real-world rows are within −2.4% .. +0.3% wall clock.

The typed leaf dictionary rows move with the build, not with the change. Four binaries
interleaved, 4 rounds, p50 MB/s — `4b678254`, block widening, the measured key-sharing binary and
the committed one:

| row | `4b678254` | widening | measured | committed |
| --- | ---: | ---: | ---: | ---: |
| Leaf Dictionary Bool - bulk | 220 | 220 | 218 | 218 |
| Leaf Dictionary Double - bulk | 220 | 216 | 219 | 214 |
| Leaf Dictionary Optional Int - bulk | 180 | 175 | 183 | 180 |
| Leaf Dictionary String - bulk | 382 | 378 | 379 | 378 |
| String values Dictionary short - bulk | 382 | 378 | 379 | 378 |
| Fast Dictionary - bulk | 1055 | 1031 | 1068 | 1032 |

The last two columns differ in a function no typed dictionary calls, and the 62 typed dictionary
symbols (`openKnownDictionaryValue`, `_openValue`, `appendEntry`, `slotIndexed`, `drainPending`)
have the same instruction and `bl` counts in both; Leaf Dictionary Double still moves 2.2% between
them. Net against `4b678254` it is 2.6% slower and the other five are within 1.3%.

## Rejected: `StreamDictionary.entryCount` in the padding in front of `table`

*Recorded 2026-12-14.*

`entryCount` was declared after `pendingSlot`, which grows `StreamDictionary<StreamValue>` from 80
to 84 bytes and moves the box of every `StreamValue` object from the 96-byte allocation class to
the 112. Declared after `storedValues` it takes the four bytes of padding a 44-byte
`StreamArray<StreamValue>` leaves, and the dictionary is 80 bytes again.

Not taken. The `StreamValue` rows do not move, the typed dictionary rows are up to 4.0% faster, and
six typed real-world rows that never touch the struct are 1.2–3.5% slower at both p50 and p0, with
the same instruction and `bl` counts in `consumeStructuralBlocks`, `consumeStringRun`,
`validateNonASCIIRun` and `PartialSink.key`/`string`/`number` and different addresses for all of
them. The saving is 16 bytes per object.

### What a `StreamValue` tree retains

*Recorded 2026-12-14.*

Bytes in use (`malloc_zone_statistics`) held by one parsed value after its stream is gone, and
allocations, for `4b678254`, the key-sharing commit, and this move:

| document | document B | `4b678254` B | key sharing B | field moved B | allocations |
| --- | ---: | ---: | ---: | ---: | ---: |
| Twitter | 631,514 | 2,388,672 | 1,444,400 | 1,424,176 | 14,164 → 9,148 |
| CITM catalog | 1,727,204 | 5,142,096 | 2,741,888 | 2,566,928 | 38,099 → 26,029 |
| GSoC 2018 | 3,327,831 | 8,443,216 | 7,574,176 | 7,513,488 | 34,991 → 29,938 |
| GitHub events | 65,132 | 217,296 | 191,760 | 188,880 | 1,496 → 1,337 |
| LLM message | 1,070,317 | 2,314,496 | 2,250,272 | 2,238,624 | 4,213 → 3,669 |
| Canada | 2,251,051 | 13,745,552 | 13,745,616 | 13,745,616 | 113,692 |
| Mesh | 723,597 | 2,223,424 | 2,211,616 | 2,211,616 | 9,396 → 7,855 |

A stream that has been reset and holds no value keeps 15,120 bytes before and 17,424 to 27,584
after: the cache's 64 slots and the key lists in them, at most 128 keys each. A value kept from
the tree keeps the whole key list it shares, the keys it does not have included.

### Measured

*Recorded 2026-12-14.*

arm64 (M1 Pro), 3 interleaved passes, key-sharing commit against the moved field. Median-of-rounds
p50 in payload MB/s (ns where a row has no payload rate), wall-clock time Δ at p50 and p0:

| row | before MB/s | after MB/s | p50 Δ | p0 Δ |
| --- | ---: | ---: | ---: | ---: |
| CITM catalog StreamValue - 16KB | 404 | 410 | −1.4% | −0.1% |
| CITM catalog StreamValue - bulk | 415 | 416 | −0.0% | −0.0% |
| Canada StreamValue - 16KB | 190 | 190 | +0.0% | +0.0% |
| Canada StreamValue - bulk | 192 | 192 | +0.0% | −0.9% |
| GSoC 2018 StreamValue - 16KB | 766 | 771 | −0.7% | +0.5% |
| GSoC 2018 StreamValue - bulk | 795 | 800 | −0.5% | +0.6% |
| GitHub events StreamValue - 16KB | 334 | 334 | −0.3% | +0.4% |
| GitHub events StreamValue - bulk | 341 | 339 | +0.6% | −0.0% |
| LLM message StreamValue - 16KB | 1542 | 1541 | +0.1% | +0.0% |
| LLM message StreamValue - bulk | 1674 | 1680 | −0.3% | −0.2% |
| Mesh StreamValue - 16KB | 466 | 472 | −1.1% | −0.2% |
| Mesh StreamValue - bulk | 468 | 470 | −0.5% | −0.4% |
| Qwen 3 workspace edit StreamValue - 16KB | 312 | 311 | +0.3% | +0.0% |
| Qwen 3 workspace edit StreamValue - bulk | 315 | 317 | −0.5% | −0.5% |
| Twitter StreamValue - 16KB | 429 | 429 | −0.1% | +0.1% |
| Twitter StreamValue - bulk | 441 | 440 | +0.1% | −0.0% |
| LLM message StreamValue - byte by byte | 532,000,000 ns | 527,000,000 ns | −0.9% | +0.0% |
| Qwen 3 workspace edit StreamValue - byte by byte | 11,600,000 ns | 11,600,000 ns | +0.0% | −0.9% |
| CITM catalog - bulk | 1154 | 1147 | +0.5% | +1.1% |
| Canada - bulk | 858 | 860 | −0.3% | −0.1% |
| Canada dynamic coordinates - bulk | 265 | 267 | −0.7% | +0.2% |
| GSoC 2018 - bulk | 1546 | 1553 | −0.5% | +0.8% |
| GitHub events - bulk | 1843 | 1813 | +1.8% | +3.0% |
| LLM message - bulk | 3403 | 3369 | +1.1% | +0.5% |
| Mesh - bulk | 815 | 822 | −0.9% | +0.1% |
| Mesh dynamic influences - bulk | 579 | 577 | +0.5% | +0.8% |
| Qwen 3 structured response - bulk | 554 | 544 | +1.8% | +1.8% |
| Twitter - bulk | 2815 | 2767 | +1.7% | +1.6% |
| Twitter escaped - bulk | 2365 | 2317 | +2.2% | +2.2% |
| Twitter full - bulk | 999 | 982 | +1.7% | +1.2% |
| LLM message - byte by byte | 124 | 119 | +3.5% | +3.5% |
| Twitter escaped - byte by byte | 101 | 101 | +0.4% | +0.2% |
| Dictionary 128 keys - discarding | 34,751 ns | 34,399 ns | −1.0% | +0.5% |
| Dictionary 128 keys - keep all | 231,807 ns | 232,063 ns | +0.1% | +0.4% |
| Dictionary 128 keys - window 16 | 272,639 ns | 270,591 ns | −0.8% | +0.6% |
| Dictionary 128 long keys - discarding | 71,359 ns | 70,015 ns | −1.9% | −0.1% |
| Dictionary 32 keys - discarding | 9,375 ns | 9,375 ns | +0.0% | +0.5% |
| Dictionary 32 keys - keep all | 49,471 ns | 49,087 ns | −0.8% | +0.4% |
| Dictionary 32 keys - window 16 | 60,639 ns | 60,031 ns | −1.0% | +0.6% |
| Dictionary 512 keys - discarding | 139,263 ns | 137,343 ns | −1.4% | +0.2% |
| Dictionary 512 keys - keep all | 1,390,591 ns | 1,400,831 ns | +0.7% | +0.6% |
| Dictionary 512 keys - window 16 | 1,518,591 ns | 1,512,447 ns | −0.4% | +0.4% |
| Dictionary 8 keys - discarding | 3,001 ns | 3,001 ns | +0.0% | +1.6% |
| Dictionary 8 keys - keep all | 11,375 ns | 11,423 ns | +0.4% | +0.8% |
| Dictionary 8 keys - window 16 | 14,215 ns | 14,167 ns | −0.3% | +0.6% |
| Dictionary repeated long keys - span open value | 9,671 ns | 9,543 ns | −1.3% | +0.0% |
| Fast Dictionary - 64B chunks | 720 | 744 | −2.9% | +0.0% |
| Fast Dictionary - bulk | 1032 | 1056 | −4.0% | +0.0% |
| Layer Dictionary bulk - partial sink | 195 | 197 | −0.9% | +0.0% |
| Layer Dictionary bulk - stream | 191 | 194 | −1.3% | −0.4% |
| Leaf Dictionary Bool - bulk | 218 | 222 | −1.6% | −0.0% |
| Leaf Dictionary Double - bulk | 215 | 220 | −2.4% | −0.8% |
| Leaf Dictionary Optional Int - bulk | 179 | 184 | −2.5% | −1.1% |
| Leaf Dictionary String - bulk | 377 | 378 | +0.0% | +0.2% |
| String values Dictionary short - bulk | 378 | 377 | +0.3% | +0.1% |
| Fast Dictionary - byte by byte | 101 | 101 | −0.7% | +0.2% |

## Landed: the unescape kernel on x86-64, 32 bytes a register

*Recorded 2026-12-23.*

`stream_parsing_unescape_blocks_avx2` (`Unescape.c`) restates the arm64 kernel for AVX2, and
`coalescedEscapedStringTail` now takes its block path on x86-64 when `blockKernelsAvailable` (whose
probe asks for BMI1 and BMI2 as well). Same slots, walk, carry, quiet and validation rules; the scalar
helpers and tables are shared, the arm64 object code is byte-identical. What differs:

- `vpmovmskb` gives exact positions, `tzcnt` answers 64 for the absent slot by itself.
- UTF-8: both 32-byte registers of a block in full, no window. Placing one register at the first
  non-ASCII byte (two when the span passes 30 bytes) measured level: LLM 15.1–15.4 against
  15.6–16.1 ns a block, Twitter escaped 35.9–36.6 against 34.7–36.3.
- A run of three-byte `\u` escapes decodes four at a time as two per 128-bit lane, joined to 32-bit
  code units by `vpmaddubsw` and `vpmaddwd`; one evaluation answers four, two or none.

The kernel alone over every escaped tail: LLM message 15.1 ns a block, GSoC 13.0 (about 145
instructions, 68% of slots retiring, so bound by uop count).

### Rejected: the escape walk out of line

*Recorded 2026-12-23.*

The walk of a block's third escape, stop or `\u` as its own function, to free the block loop of about
fourteen spills: LLM 15.1 → 16.4 ns a block, GSoC 13.2 → 14.0, Twitter escaped 35.9 → 37.4.

### Measured

*Recorded 2026-12-23.*

x86 (i7-10710U), pinned-layout builds against `df532560`, one interleaved pass, p50 MB/s:

| Row | before | after | Δ |
| --- | ---: | ---: | ---: |
| LLM message - bulk | 2517 | 3621 | +43.9% |
| LLM message - bulk discarding | 1805 | 2315 | +28.3% |
| Twitter escaped - bulk | 1136 | 1251 | +10.1% |
| GSoC 2018 - bulk | 3171 | 3433 | +8.3% |
| Twitter - bulk | 1478 | 1550 | +4.9% |
| Qwen 3 workspace edit - bulk | 1417 | 1408 | −0.6% |

## Landed: the x86-64 UTF-8 validator keeps every byte in registers

*Recorded 2026-12-23.*

What the arm64 validator already did (above), for `stream_parsing_utf8_validate_avx2`: no zero-padded
stack scratch. A run under 32 bytes is the 32 bytes ending at `to` with the lanes before `from` cleared,
the first block's previous-byte views are `vpalignr` against zero, the tail is the last 32 bytes again,
and the errors are ORed and tested once at the end. Runs of 33 and 34 bytes borrow the first block's
views; a run within the first 35 bytes of its buffer still goes through a scratch. 4M random runs agree
with the scalar validator.

Kernel alone (i7-10710U), ns a call:

| Run | before | after |
| --- | ---: | ---: |
| 6–30 B | 13.5 | 5.9 |
| 33 B | 23.4 | 7.2 |
| 60 B | 24.1 | 6.3 |
| 120 B | 26.9 | 9.5 |
| 600 B | 51.6 | 36.6 |
| 3000 B | 184 | 164 |

End to end, one interleaved pass, p50: Twitter +2.0% raw / +0.9% typed, Twitter spaced +2.8%,
GitHub +0.4%, CITM +0.4%, GSoC −0.3%.

## Landed: a cheaper structural classifier on x86-64

*Recorded 2026-12-23.*

`vpmovmskb` and the compares in front of it share ports 0 and 1, and they bound the AVX2 classifier. It
now makes five masks, whitespace and separators each from one table lookup and one compare (separators
with bit 5 set, simdjson's folding), where it made six and classified every byte into eight sets. The sixth mask was the
bytes outside strings that start no token. Such a byte now stays in `starts`, and the walk rejects it in
order, at the ladder's offset and for its reason; `needs_scalar` is left with control bytes inside
strings. `:`, form feed and 0x1A join `scalar_end`. arm64 is unchanged, and so is the skip classifier,
whose loop looks at no byte that could reject one.

Kernel alone: 14.5 → 11.3 ns a block (throughput), 13.8 → 12.9 (latency). End to end with the validator
above, one interleaved pass, p50:

| Row | before | after | Δ |
| --- | ---: | ---: | ---: |
| Twitter - bulk | 1556 | 1657 | +6.5% |
| Twitter - bulk discarding | 1606 | 1676 | +4.4% |
| CITM catalog - bulk | 1795 | 1915 | +6.7% |
| GSoC 2018 - bulk | 3429 | 3551 | +3.6% |
| Twitter spaced - bulk | 1322 | 1415 | +7.0% |
| GitHub events - bulk | 1826 | 1923 | +5.3% |

`BlockClassifierTests` now runs on x86-64 too, and `StructuralBlockWalkTests` writes every byte value over
every position of a block and compares the error with the ladder's.

## Landed: the block walk's masks without variable shifts on x86-64

*Recorded 2026-12-23.*

On baseline x86-64 a shift by a variable count is three micro-operations and takes `rcx`. Every such shift
in `consumeStructuralBlocks` made a mask from the position of some mask's lowest set bit, so the x86
spelling now makes it from the bit: `m ^ (m - 1)`, `~m & (m - 1)`, `-((m & -m) << k)`. A bit shifted out
leaves an empty mask, which ends the block, so the tests for a string closing on byte 62 or 63 go too.
`throughLowest`, `belowLowest` and `fromLowest` keep the arm64 spelling as it was.

The raw walk's specialization: 1118 → 1099 instructions, 22 → 15 shifts by `cl`, 156 → 185 stack
references. One interleaved pass, p50 MB/s:

| Row | before | after | Δ |
| --- | ---: | ---: | ---: |
| Twitter - bulk | 1657 | 1665 | +0.5% |
| Twitter - bulk discarding | 1663 | 1728 | +3.9% |
| CITM catalog - bulk | 1913 | 1980 | +3.5% |
| GSoC 2018 - bulk | 3529 | 3637 | +3.1% |
| Twitter spaced - bulk | 1414 | 1412 | −0.1% |
| GitHub events - bulk | 1924 | 1965 | +2.1% |

## Landed: the skip loop in C on x86-64

*Recorded 2026-12-23.*

`consumeSkipBlocks` called the AVX2 classifier once a block, which rebuilt ten vector constants, returned
its answer through memory and ran `vzeroupper` each time. On x86-64 the whole loop is now
`stream_parsing_skip_blocks_avx2`, with the classifier inlined and the constants in registers. It handles
accepted blocks, matching brackets and well formed UTF-8, and stops at anything else, which the Swift side
settles in the order it always did. arm64, where the classifier is inlined already, keeps the Swift
loop. One interleaved pass against the walk change above: Twitter discarding 1728 → 1825 MB/s (+5.6%); the
five raw rows, which skip nothing, −0.2..+0.6%.

## Landed: the x86-64 skip loop checks UTF-8 as it classifies

*Recorded 2026-12-23.*

The loop above deferred UTF-8 to a validator call per stretch of non-ASCII blocks, which read those blocks a
second time. Now each non-ASCII block is checked where it is classified, and the ASCII block after one only
for a sequence cut in front of it. A block that fails goes to the scalar loop from its first byte, as every
block the classifier will not judge does, so the loop has no invalid stop, no outstanding range and
nothing for the Swift side to settle (`consumeSkipBlocks` 176 → 136 instructions). Kept for that: the
throughput is level. arm64 keeps the deferred check.

The loop alone over whole documents (i7-10710U), ns a block:

| Document | deferred | in the loop |
| --- | ---: | ---: |
| Twitter | 10.58 | 10.72 |
| Twitter spaced | 10.66 | 11.02 |
| LLM message | 11.17 | 10.38 |
| CITM catalog | 11.82 | 11.90 |
| GSoC 2018 | 8.02 | 8.05 |

Twitter has 552 such stretches in 9867 blocks, so there were few calls to save. Two spellings were slower.
The previous-byte views of a block's first register by `vperm2i128` and `vpalignr` from the block before,
with the ASCII block checked in full: Twitter +4.6%. The same without marking the check unlikely, which is
what makes its vectors the ones that spill: Twitter +6.7%, and all-ASCII CITM +6.5%.

End to end, best of three interleaved passes, p50 MB/s:

| Row | before | after | Δ |
| --- | ---: | ---: | ---: |
| Twitter - bulk discarding | 1816 | 1826 | +0.6% |
| Twitter - 16KB chunks discarding | 1728 | 1734 | +0.3% |
| Twitter spaced - bulk discarding | 1535 | 1549 | +0.9% |
| GitHub events - bulk discarding | 1271 | 1265 | −0.5% |
| GSoC 2018 - bulk discarding | 1181 | 1205 | +2.0% |
| LLM message - bulk discarding | 2309 | 2243 | −2.9% |
| CITM catalog - bulk discarding | 753 | 739 | −1.9% |

The last two read +1.3% and +0.1% over four more passes.

## Rejected: a 64-byte string run scanner on x86-64

*Recorded 2026-12-23.*

`stream_parsing_string_run_avx2` at 64 bytes and one branch an iteration with arm64's
`(c ^ 2) <= 0x20 || c == '\\'` test, and the same test in the inlined 16-byte tier. The kernel gained at
almost every length; the parse did not (three interleaved passes: GSoC +0.3%, Twitter discarding −0.4%).

| Run, average | before | after |
| --- | ---: | ---: |
| 10 B | 4.11 | 4.23 |
| 40 B | 6.45 | 4.75 |
| 100 B | 9.15 | 7.58 |
| 500 B | 27.2 | 19.5 |
| 2000 B | 105.5 | 83.0 |

(ns a run, i7-10710U.)

## Rejected: the short-ASCII dictionary key path on x86-64

*Recorded 2026-12-23.*

`_streamMakeKeyString`'s arm64 path (word loads, then `String(unsafeUninitializedCapacity:)`) against
`String(decoding:as:)` over twelve Twitter keys: 29.9 against 29.8 ns a key. Not built into the library.

## Measured: the four x86-64 changes together

*Recorded 2026-12-23.*

i7-10710U, pinned-layout builds, one interleaved pass, p50 MB/s. `before` is `df532560`, `unescape` adds
the escaped tail kernel, `after` adds the validator, the classifier, the walk's masks and the skip loop:

| Row | before | unescape | after | Δ |
| --- | ---: | ---: | ---: | ---: |
| Twitter - bulk | 1470 | 1553 | 1657 | +12.7% |
| Twitter - bulk discarding | 1562 | 1611 | 1818 | +16.4% |
| Twitter - 16KB chunks discarding | 1503 | 1544 | 1734 | +15.4% |
| Twitter escaped - bulk | 1134 | 1256 | 1250 | +10.2% |
| CITM catalog - bulk | 1839 | 1800 | 1989 | +8.2% |
| CITM catalog - bulk discarding | 710 | 714 | 746 | +5.1% |
| GSoC 2018 - bulk discarding | 1161 | 1184 | 1195 | +2.9% |
| GitHub events - bulk discarding | 1166 | 1166 | 1266 | +8.6% |
| Canada - bulk | 708 | 715 | 715 | +1.0% |
| Canada - bulk discarding | 464 | 467 | 468 | +0.9% |
| Mesh - bulk | 667 | 668 | 670 | +0.4% |
| LLM message - bulk | 2535 | 3701 | 3679 | +45.1% |
| Qwen 3 workspace edit tool call - bulk | 1418 | 1409 | 1351 | −4.7% |

Qwen's 564 bytes are placement: every function its raw row runs is instruction for instruction the same in
the last three builds, at other addresses, and it reads 1441, 1403 and 1364 in them.

## Landed: separate benchmark selections and compare equivalent streaming updates

*Recorded 2026-12-26.*

Removed 64 redundant rows and added eight streaming rows. Default timings exclude ARC
and malloc counters. Apple M1 Pro, arm64, Swift 6.4.2, release build `88ed5a0a`. One serial run
per selection, p50, three warmups per row. Times include the driver and exclude the build.
Reading the latest edit after every chunk took 927 µs per document by view and 624 µs by
snapshot. At every 16 chunks they took 209 µs and 210 µs.

| Selection | Rows | Elapsed |
| --- | ---: | ---: |
| `routine` | 52 | 2m 06s |
| `compare` | 48 | 2m 14s |
| `all` | 563 | 15m 55s |

Raw and Partial from `routine`. Twitter full uses the same bytes as Twitter. Raw processes
every event. The five-field Twitter partial skips undeclared containers.

| Bulk (MB/s) | Raw | Partial |
| --- | ---: | ---: |
| Twitter | 2403 | 2921 |
| Twitter full | — | 1122 |
| Twitter escaped | 1877 | 2455 |
| Canada | 1283 | 867 |
| CITM catalog | 2805 | 1297 |
| GSoC 2018 | 5023 | 1908 |
| GitHub events | 2761 | 2081 |
| LLM message | 5319 | 3743 |
| Mesh | 985 | 834 |
| Qwen 3 search tool call | 1352 | 365 |

Whole Swift models from `compare`. All three decoders produced equal values for each input.
Twitter full decodes the statuses, omitting the root search metadata.

| E2E decode (MB/s) | StreamParsing | JSONDecoder | swift-yyjson |
| --- | ---: | ---: | ---: |
| Twitter | 2287 | 311 | 1779 |
| Twitter full | 373 | 112 | 223 |
| Twitter escaped | 1941 | 221 | 1422 |
| Canada | 622 | 51 | 31 |
| CITM catalog | 717 | 110 | 144 |
| GSoC 2018 | 814 | 227 | 238 |
| GitHub events | 752 | 173 | 359 |
| LLM message | 1272 | 266 | 674 |
| Mesh | 364 | 36 | 23 |
| Qwen 3 search tool call | 142 | 38 | 38 |
| Qwen 3 workspace edit tool call | 376 | 96 | 215 |
| Qwen 3 structured response | 254 | 75 | 100 |

Seeded 1–32 byte chunks. Qwen rows from `compare`, LLM message from `routine`. Observations
include the final chunk. PartialJSONDecoder 1.0.2 repairs and decodes the accumulated input.
The every-chunk repair rows collected three samples for the edits and ten for the response
in the three-second measurement window.

| E2E stream (kB/s) | View | Snapshot | PartialJSONDecoder |
| --- | ---: | ---: | ---: |
| LLM message, every chunk | 27903 | 48383 | — |
| Qwen 3 workspace edit tool call, every chunk | 25039 | 37215 | 19 |
| Qwen 3 workspace edit tool call, every 16 chunks | 111487 | 110463 | 304 |
| Qwen 3 structured response, every chunk | 91327 | 51263 | 36 |
| Qwen 3 structured response, every 16 chunks | 122943 | 103743 | 587 |

| E2E stream (µs/document) | View | Snapshot | PartialJSONDecoder |
| --- | ---: | ---: | ---: |
| Qwen 3 workspace edit tool call, every chunk | 927.2 | 624.1 | 1,210,000.0 |
| Qwen 3 workspace edit tool call, every 16 chunks | 208.5 | 210.3 | 76,200.0 |
| Qwen 3 structured response, every chunk | 125.6 | 223.7 | 318,000.0 |
| Qwen 3 structured response, every 16 chunks | 93.4 | 110.6 | 19,500.0 |

Separate allocation build with malloc-interposer 1.6.2 and the same Qwen schedules.

| Allocations per document | View | Snapshot | PartialJSONDecoder |
| --- | ---: | ---: | ---: |
| Qwen 3 workspace edit tool call, every chunk | 3200 | 538 | 708581 |
| Qwen 3 workspace edit tool call, every 16 chunks | 579 | 482 | 45578 |
| Qwen 3 structured response, every chunk | 235 | 386 | 260919 |
| Qwen 3 structured response, every 16 chunks | 235 | 277 | 16656 |

Instrumentation sample at `6f64df80`. CITM decoding measured 718 MB/s without counters,
523 with ARC counting and 683 with malloc-interposer 1.3.1 counting. Each column is one run.

| Instrumentation sample (MB/s) | Timing | ARC counts | Malloc counts |
| --- | ---: | ---: | ---: |
| Raw Twitter | 2411 | 2403 | 2409 |
| Partial Twitter | 2921 | 2879 | 2895 |
| Partial Twitter full | 1125 | 1036 | 1060 |
| Partial CITM catalog | 1289 | 1184 | 1244 |
| Partial LLM message | 3709 | 3507 | 3555 |
| E2E Twitter full | 375 | 289 | 355 |
| E2E CITM catalog | 718 | 523 | 683 |
| E2E LLM message | 1277 | 1161 | 1218 |

## Landed: collection views and `StreamArray`'s sizes specialise in the client

*Recorded 2026-12-27.*

On Swift 6.4 reading the latest element through a view cost more than taking a snapshot. The view's
subscript was not `@inlinable`; 6.3 specialised it anyway and 6.4 does not, so each read ran the
generic body and copied the whole array to read `count`. Three changes, measured cumulatively:

1. `@inlinable` on the `StreamArray` and `StreamDictionary` views, `StreamPointerView.init` and their
   `streamView` functions.
2. `@inlinable` on `StreamArray`'s block-shift constants. `sealedCount` reads `defaultBlockShift`, a
   generic call at 1,452 sites in the benchmark binary and 10 after.
3. `count`, `isEmpty` and `last` declared on `StreamArray`. With 2 alone the optimiser outlined
   `Collection`'s defaults with a copy of the open element, and the edits snapshot lost 12%.

i7-10710U, x86-64, Swift 6.4.0, default flags, pinned to one core. p50, median of two rounds.
arm64 is not measured yet.

| 1–32 B chunks | 1 | 1 + 2 | 1 + 2 + 3 |
| --- | ---: | ---: | ---: |
| Qwen 3 workspace edit, view (kB/s) | 44991 | 50399 | 58207 |
| Qwen 3 workspace edit, snapshot (kB/s) | 26639 | 23047 | 28631 |
| LLM message, view (kB/s) | 61807 | 75071 | 86687 |
| LLM message, snapshot (kB/s) | 31631 | 30623 | 34207 |
| E2E decode Mesh (MB/s) | 250 | 365 | 363 |

Before and after all three, median of three interleaved rounds of `routine`.

| E2E stream (kB/s) | Before | After | Change |
| --- | ---: | ---: | ---: |
| LLM message, 1–32 B, view | 18207 | 86911 | +377% |
| LLM message, 1–32 B, snapshot | 31295 | 34239 | +9.4% |
| LLM message, 1400 B, view | 449279 | 582655 | +30% |
| LLM message, 1400 B, snapshot | 424191 | 435199 | +2.6% |
| Qwen 3 workspace edit, 1–32 B, view | 18031 | 57279 | +218% |
| Qwen 3 workspace edit, 1–32 B, snapshot | 26607 | 28495 | +7.1% |
| Qwen 3 workspace edit, 1400 B, view | 186751 | 213375 | +14% |
| Qwen 3 workspace edit, 1400 B, snapshot | 181119 | 183807 | +1.5% |
| Qwen 3 structured response, 1–32 B, view | 54815 | 60607 | +11% |
| Qwen 3 structured response, 1–32 B, snapshot | 32159 | 36351 | +13% |
| Qwen 3 structured response, 1400 B, view | 141567 | 152831 | +8.0% |
| Qwen 3 structured response, 1400 B, snapshot | 130687 | 138111 | +5.7% |

| E2E decode (MB/s) | Before | After | Change |
| --- | ---: | ---: | ---: |
| Twitter | 1371 | 1410 | +2.8% |
| Twitter full | 177 | 178 | +0.6% |
| Canada | 352 | 408 | +16% |
| CITM catalog | 420 | 479 | +14% |
| Mesh | 243 | 362 | +49% |
| Qwen 3 search tool call | 66 | 73 | +11% |
| Qwen 3 structured response | 148 | 159 | +7.4% |

The Raw and Partial rows moved between -1.6% and +2.6%. `Boundary non-ASCII - 3B chunks` lost 5.6%
in every round. It parses into a counting sink, and the string functions it runs are
instruction-identical in both binaries with different alignment, so this is placement.

Allocations per document are unchanged. The Qwen edits view still makes 3,201 against 403 for the
parse alone, one for each `guard let` that binds a view.

## Landed: stream every benchmark payload

*Recorded 2026-12-27.*

Every real payload now has a stream row, and the rows report the time per update, final model
included, so documents of different sizes compare. Library source as in the previous section.
Apple M1 Pro, arm64, Swift 6.4.2, release build `ed124361`. One serial run per selection, p50.

| Selection | Rows | Elapsed |
| --- | ---: | ---: |
| `routine` | 52 | 2m 05s |
| `compare` | 70 | 4m 15s |

The collection views of the previous section on arm64, before and after, median of three
interleaved rounds of `routine`. `Boundary unicode escaped` lost 10% in every round. All 421 parser
and string functions compared have the same instructions apart from immediates, so I read it as
placement. No Raw or Partial row moved more than 2.3%.

| arm64 | Before | After | Change |
| --- | ---: | ---: | ---: |
| LLM message, 1–32 B, view (kB/s) | 27711 | 112191 | +305% |
| LLM message, 1–32 B, snapshot (kB/s) | 47583 | 51711 | +8.7% |
| LLM message, 1400 B, view (kB/s) | 719871 | 961535 | +34% |
| Qwen 3 workspace edit, 1–32 B, view (kB/s) | 24959 | 76991 | +208% |
| Qwen 3 workspace edit, 1–32 B, snapshot (kB/s) | 37503 | 39711 | +5.9% |
| Qwen 3 structured response, 1–32 B, view (kB/s) | 92031 | 115455 | +25% |
| Qwen 3 structured response, 1–32 B, snapshot (kB/s) | 51583 | 57503 | +11% |
| E2E decode Mesh (MB/s) | 366 | 579 | +58% |
| E2E decode Canada (MB/s) | 619 | 773 | +25% |
| E2E decode CITM catalog (MB/s) | 714 | 792 | +11% |
| E2E decode Qwen 3 search tool call (MB/s) | 143 | 157 | +9.8% |
| E2E decode Twitter (MB/s) | 2309 | 2323 | +0.6% |
| E2E decode GSoC 2018 (MB/s) | 791 | 754 | -4.7% |
| Real CITM catalog - bulk (MB/s) | 2829 | 2765 | -2.3% |
| Boundary unicode escaped - 3B chunks (MB/s) | 304 | 273 | -10% |

Raw and Partial from `routine`, the rest from `compare`.

| Bulk (MB/s) | Raw | Partial |
| --- | ---: | ---: |
| Twitter | 2401 | 2931 |
| Twitter full | — | 1134 |
| LLM message | 5323 | 3747 |
| Qwen 3 search tool call | 1352 | 376 |
| Twitter escaped | 1884 | 2453 |
| Canada | 1283 | 874 |
| CITM catalog | 2765 | 1306 |
| GSoC 2018 | 5015 | 1940 |
| GitHub events | 2787 | 2071 |
| Mesh | 989 | 833 |

| E2E decode (MB/s) | StreamParsing | JSONDecoder | swift-yyjson |
| --- | ---: | ---: | ---: |
| Twitter | 2307 | 309 | 1784 |
| Twitter full | 373 | 111 | 223 |
| LLM message | 1279 | 268 | 677 |
| Qwen 3 workspace edit tool call | 385 | 96 | 213 |
| Qwen 3 search tool call | 157 | 39 | 39 |
| Qwen 3 structured response | 270 | 75 | 100 |
| Twitter escaped | 1954 | 220 | 1429 |
| Canada | 779 | 49 | 31 |
| CITM catalog | 799 | 108 | 145 |
| GSoC 2018 | 822 | 228 | 237 |
| GitHub events | 766 | 173 | 359 |
| Mesh | 579 | 37 | 23 |

Read after every chunk. PartialJSONDecoder 1.0.2 has no row where one pass takes over a minute. A
pass took 155 s on CITM catalog and 282 s on GSoC 2018, with the three probes running together.
Canada was stopped unfinished after more than 9 minutes. Mesh would take the better part of an hour, extrapolated from
prefixes of up to 200 kB: for each value that starts with `-` the decoder scans the document from
its start. It fails on 419 of Twitter's 451 prefixes. It walks the text by `Character`, and one
string starts with U+FF9F, which joins the opening quote. LLM message and Twitter escaped are one
sample each, the workspace edits three.

| Average update (ns) | View | Snapshot | PartialJSONDecoder | Updates |
| --- | ---: | ---: | ---: | ---: |
| Twitter, 1400B chunks | 805 | 962 | — | 452 |
| LLM message, 1400B chunks | 1421 | 1834 | 29900000 | 765 |
| Qwen 3 workspace edit tool call, 1-32B chunks | 212 | 410 | 849919 | 1410 |
| Qwen 3 search tool call, 1-32B chunks | 204 | 314 | 22655 | 37 |
| Qwen 3 structured response, 1-32B chunks | 139 | 283 | 449023 | 704 |
| Twitter escaped, 1400B chunks | 978 | 1140 | 25500000 | 402 |
| Canada, 1400B chunks | 1983 | 2393 | — | 1608 |
| CITM catalog, 1400B chunks | 1860 | 2407 | — | 1234 |
| GSoC 2018, 1400B chunks | 1873 | 3993 | — | 2378 |
| GitHub events, 1400B chunks | 2044 | 2433 | 3084287 | 47 |
| Mesh, 1400B chunks | 2505 | 2873 | — | 517 |

Separate allocation build with malloc-interposer 1.6.2, whole document over its updates.

| Allocations per update | View | Snapshot | PartialJSONDecoder | Updates |
| --- | ---: | ---: | ---: | ---: |
| Twitter, 1400B chunks | 1.67 | 0.878 | — | 452 |
| LLM message, 1400B chunks | 4.46 | 5.16 | 5850 | 765 |
| Qwen 3 workspace edit tool call, 1-32B chunks | 2.27 | 0.382 | 503 | 1410 |
| Qwen 3 search tool call, 1-32B chunks | 1.54 | 0.811 | 59.4 | 37 |
| Qwen 3 structured response, 1-32B chunks | 0.334 | 0.548 | 371 | 704 |
| Twitter escaped, 1400B chunks | 1.71 | 1.01 | 4170 | 402 |
| Canada, 1400B chunks | 3.16 | 2.48 | — | 1608 |
| CITM catalog, 1400B chunks | 3.45 | 4.77 | — | 1234 |
| GSoC 2018, 1400B chunks | 8.02 | 10.2 | — | 2378 |
| GitHub events, 1400B chunks | 9.57 | 8.06 | 549 | 47 |
| Mesh, 1400B chunks | 0.663 | 2.13 | — | 517 |

Read every 16 chunks of 1–32 bytes.

| Every 16 chunks | View | Snapshot | PartialJSONDecoder | Updates |
| --- | ---: | ---: | ---: | ---: |
| Qwen 3 workspace edit tool call, average update (ns) | 1858 | 2325 | 859135 | 89 |
| Qwen 3 workspace edit tool call, allocations per update | 6.51 | 5.42 | 512 | 89 |
| Qwen 3 structured response, average update (ns) | 2035 | 2439 | 439295 | 44 |
| Qwen 3 structured response, allocations per update | 5.34 | 6.3 | 379 | 44 |
