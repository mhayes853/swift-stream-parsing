# Swift Stream Parsing
You are working on Swift Stream Parsing, a blazingly fast and convenient library for parsing JSON (or any format in the future) incrementally by streaming observable values from incomplete payloads. This library exist because certain problems require structured observable parsing (eg. structured output streaming from LLMs) when full JSON payloads are pending or are otherwise incomplete. 

`Decodable` and `JSONDecoder` do not work in these scenarios because they require the full output to be present, which may be expensive or impossible. 

Traditional SAX parsers also fail here, because they generally only emit completed values where as we want to emit updates down to the byte level. Furthermore, such parsers often lack a typed convenience layer. Though this library can also be used like traditional SAX parser in (mostly) pure Swift if desired.

## Basic Rules

We MUST run performance benchmarks (especially throughput) on the real world data sets after every change. Even subtle changes to a tiny number of lines of code can have a negative impact depending on how the Swift compiler handles optimizing, inlining, layout, etc. Furthermore, microbenchmarks on a single function do not guarantee E2E performance gains (and may even be losses!).

Build with `./Benchmarks/bench build` and run `./Benchmarks/bench routine` after each performance
change. This selection covers real-world Raw, Partial, E2E decode and E2E stream throughput.
Use `./Benchmarks/bench compare` for cross-library results and `./Benchmarks/bench all` for
exhaustive coverage. Run the selections serially. `./Benchmarks/bench list routine` shows the
exact rows. Keep focused `run` filters for diagnosing changes.

Report median (p50) throughput from the normal release build. Keep best samples for optimization
diagnostics. E2E stream reports decimal kB/s, the other payload rows MB/s. Run ARC and allocation
diagnostics separately as described in `Benchmarks/README.md`. Their counters change timings.

Right now, we're primarily focused on ARM for optimizations, but the parser also works on x86 and other architectures that support Swift (just a bit slower).

Some operations are better expressed in C than in Swift due to either incompatabilities (eg. Unrepresentable SIMD instructions) or data layout issues (eg. Pow 10 table for Eisel-Lemire fast float). `StreamParsingShims` is the target for that.

Perform rigourous analysis on the underlying assembly whenever you make a change to a critical parsing component, and surface those in your communications. (Also note that lower instruction count != faster code.)

Feel free to use whatever advanced features (including underscored attributes) in Swift that you need to achieve maximum performance.

We have dedicated data types for streaming collections which includes dictionaries, arrays, and strings. These types prioritize speed whilst trying to keep a semblance of convenience.

The convenience layer is zero-copy by default as one can produce snapshots of the parsed data on-demand (down to the individual field level). However, various convenience APIs (such as the async sequences) will generally take a full snapshot of the value. This is because each parseable type is required to have a `~Copyable` and `~Escapable` view associated type, which generally is a container for a typed unsafe pointer to the value.

We rely on SIMD heavily to scan and process multiple bytes at a time using various known algorithms. In some cases where we don't have enough data to fill a full SIMD register, SWAR can be faster. Make sure to always benchmark SIMD vs SWAR if you consider using either approach.

## Comments

A comment says **why**: what the reader cannot get from the code under it. Most code needs none.

Write one for:

- A decision that looks wrong or arbitrary, and what it was chosen over. Performance code is full
  of these. Give the reason and at most the one number that settled it, then name the
  `PROGRESSION.md` section if there is one. The measurements stay in the log.
- An invariant or a precondition that the code relies on and does not check.
- A constraint from outside: a compiler bug, a CPU's behaviour, a rule of the JSON grammar.
- A trick that cannot be read off the code (a bit hack, a packed layout). Name the algorithm, or
  say what it computes, in a line.

Do not write one that restates the code, narrates its steps, repeats a declaration's name, says
what the code used to be, or repeats a reason given elsewhere. If a comment is needed to follow
ordinary code, rename or restructure the code.

Keep it to a sentence or two. When a change makes a comment stale, fix or delete it in the same
change.

- `///` on public API is documentation: say what it does for the caller, its preconditions, what it
  throws, and keep usage examples. Everything else takes `//`, under the rule above.
- A test's name says what it checks. Comment on why the case exists when that is not obvious, such
  as the bug it pins.
- `// MARK:` headings are fine.
- `Web/src/docs/Person.expansion.swift` is exempt: its comments are the guide's prose (see
  [The docs](#the-docs)).

## The measurement log

`PROGRESSION.md` is where experiments and their measurements are written down, landed and
rejected alike. A rejected experiment is the reason a decision does not get re-litigated, so it is
recorded with the same care as one that landed.

An entry is brief: what changed, the verdict, the headline numbers and the measurement tables.
Leave out the derivation and the investigation narrative. Record the verdict in the section title
(`Landed: …` / `Rejected: …`), and open every section with the day it was recorded, as a
`*Recorded YYYY-MM-DD.*` line under the heading, so the log reads chronologically.

The site does not render the log. It reads one thing from it: the benchmark charts' numbers (see
below).

## The site

`Web/` is the project's site. It has three parts, and each is a *view* over something that
already exists in the repository rather than a second place to keep it:

- **The walkthrough** (home page): one document parsed a chunk at a time, drawn from a recording
  of the shipped parser.
- **The benchmark charts** (home page): four tables out of one section of `PROGRESSION.md`.
- **The docs**: a guide whose code is the README's and the macro tests', and the DocC reference
  built from the source comments. For now nothing on the site links to either. The guide still
  opens at `#/docs`, in a chunk of its own that only that address downloads.

It is a site for someone deciding whether to use the library and for someone using it. It is not
a research archive: no source listings, no disassembly, no experiment log.

**Keep the prose descriptive, and keep it short.** State what a step does; drop the adjectives. On
the walkthrough the only prose is a step's title and one or two sentences under it saying what
changed. If a drawing needs a paragraph to be understood, the drawing is wrong.

**The site is drawn as a river of bytes** that passes through glass braces beside the headline and
bends around the pointer. What only this drawing has is in `Web/src/flow/`:

- `tokens.css`: its variables. Every font, corner radius and colour, once for dark and the colours
  again for light. `Web/src/styles.css` and the component stylesheets hold structure only and
  read these. A component never hard-codes a colour; text on an accent fill uses `--on-accent`.
- `look.css`: rules of its own, nested in one block under `:root` so that they outrank the
  component rules they adjust.
- `River.tsx` (its arithmetic in `course.ts`, its lines in `water.ts`), `Backdrop.tsx` and the hero's demo,
  `Demo.tsx` (its arithmetic in `pour.ts`, its transport in `usePour.ts`).

- `TopBar.tsx` (`topbar.css`, its lens in `lens.ts`): two panes of glass, the name and the links,
  with the page showing between them and through them. A lens sits over the section being read and
  over none above the first. Once the page is scrolled the name folds into the mark; on a phone
  the links to the sections take its place.

The demo plays by itself, pass after pass, for as long as it is in view, and has no controls. Each
chunk arrives as a packet and is read from left to right. When the value changes, the reading
stops while the addition travels to its field. The connections show which fields each chunk
updated. Hover or focus a completed packet to isolate its updates; press one to go to the end of
that chunk. On narrow screens only the matching highlights remain. The demo and the walkthrough
sit straight on the page, with no card around them.

- `src/lib/theme.test.ts` holds the variables to their shape: each one read is set, each one set is
  read, and light restates only colours.
- The script in `Web/index.html` sets the colour scheme before first paint, so it repeats the key
  the choice is stored under. The same test compares it with `theme.ts`.
- Fonts are self-hosted through `@fontsource*`. Nothing on the page is fetched from another origin.
- A headline states what the library does and every figure about the library is one the chart
  cites. A reading of the page itself (the bytes of the demo that have arrived) is labelled as that.

**Motion shows bytes arriving or answers the reader.** The page may move by itself, but what moves
is the stream: text being put down, the river. Decoration that says nothing about
arriving data does not belong.

- **The hero's demo is the recording at a byte count.** The count is its only state
  (`src/flow/usePour.ts`): it runs up by itself while the demo is in view, stopping at the end of
  each chunk, and a press on a packet sets it. Everything drawn is read off `walkthrough.json` at
  that count (`src/home/demo.ts`): the chunk it falls in, the value of the last step whose bytes
  are all in, the kind of token it stops inside. It is not a second description of the parser and
  must not become one.
- `src/fx/`: `Arrive` resolves a heading out of noise (the text is in the page whole for a screen
  reader, and every character holds its place from the start); `scroll.ts` says how fast the page
  is being scrolled.
- A loop that runs by itself (the river, the demo) stops while it is off screen or the tab is
  hidden, and leaves the text over it readable.
- Under `prefers-reduced-motion` the demo is drawn finished and can still be moved by hand, text
  does not arrive, no loop runs and every transition is instant.
- **What moves on every frame is drawn cheaply.** The river's lines are ribbons in WebGL
  (`water.ts`): stroked on a 2D canvas, each is a mask the size of the page, and fifty of them held a
  laptop's integrated graphics to 15 frames a second. Do not put a `filter`, a `mask` or a
  `backdrop-filter` on something large that repaints as the page scrolls or the river runs. The top
  bar's two small panes are the exception, and were measured. Measure a
  change to an effect in a browser that is drawing on real graphics hardware.
- A panel that fills in over time is laid out at its final size from the first frame, so nothing
  below it moves.

### The walkthrough is recorded, never described

`Sources/StreamParsingSiteTool` feeds one document (`WalkthroughRecorder.document`) to the shipped
`JSONParser` in the chunks written beside it (`WalkthroughRecorder.cuts`), with a real
`PartialSink` over a real `StreamSchema`, and writes what happened to
`Web/generated/walkthrough.json`. The file is committed, so the site builds without a Swift
toolchain and a change in the parser shows up as a diff.

```sh
./Web/generate            # re-records Web/generated/walkthrough.json
```

**Run it after any change to the parser, a kernel, the sink, the storage types or the recorder,
and commit the result with the change.** A kernel whose signature changes needs its scene in the
recorder updated alongside it. The file carries no timestamp: regenerating it changes nothing
unless the parser did.

The recording is a list of *steps*. A step is a stretch of input the parser deals with in one go —
a structural byte, a key, a run of string content, an escape, a number — and carries the sink
calls the parse made while consuming it, the value, frame stack and string storage the sink held
afterwards, and its *scenes*: the kernels that ran over those bytes, with their intermediates.

Nothing in it is written from memory:

- The recorder `@testable import`s `StreamParsingCore` and reads stored state off the shipped
  types: the parser's `state`, `depth`, `containers`, token buffer and pending UTF-8 bytes;
  `PartialSink.frames`; the `StreamString`'s inline count and blocks. `@testable` needs only the
  `-enable-testing` that SwiftPM passes in debug, which is what `./Web/generate` builds, so no
  library source changes to allow it.
- Where a kernel's intermediates are not observable from outside it, the scene mirrors the body
  with the same `package` primitives and is then held to something the parse observably did: the
  span the sink was handed, the `NumberInfo` it received, the field index the frame recorded, the
  `Double` that was stored, the cursor `consumeSkipRun` ended on.
- **A lookup table or a constant is recovered, never copied.** Tables that are `package` symbols
  are read directly; the whitespace table is a literal inside a function, so it is reconstructed
  by probing the shipped `streamIsWhitespace` over all 256 bytes; a simple escape's cell is what
  `streamDecodeSimpleEscape` returns for its selector. The inline string capacity, the field
  offsets and the field table's strategy threshold are read off the shipped types. Editing any of
  them in the parser moves the walkthrough with nobody having to remember it.

Five checks go into the bundle as `verified`, and `./Web/generate` fails if any is false:

| check | what it holds |
| --- | --- |
| `events` | the sink calls the walk predicts for each step are the calls the parser made, in order |
| `states` | the state, depth and container bits written on each step are the parser's own fields after it has consumed exactly that prefix of the same chunks |
| `content` | the string content delivered in each chunk is the decoded content the steps in it account for |
| `scenes` | every scene agrees with the shipped kernel and with what the sink observed |
| `value` | the finished value is the one the document describes, by Foundation's parse of it |

One caveat on `value`: on Linux, `JSONSerialization` hands a seventeen-digit number back as an
`NSDecimalNumber` whose `doubleValue` is two ULPs off, so the score is compared through the
standard library's `Double.init(_:)` on Foundation's decimal text instead.

**What the recording does not cover.** Every chunk is under 64 bytes, so the parse stays on the
scalar ladder (`structuralRun` → `consumeStructural`) and nothing in the recording is meant to
depend on the architecture: no block walk, no hash. CI holds that, by re-recording on arm64 and
comparing with the committed file. The 64-byte structural and skip block walks are therefore not
in the walkthrough. Drawing them needs a second document with chunks of 64 bytes or more,
recorded on arm64.

The document is chosen to hit each thing worth showing once: a key and a short integer in place, a
key cut by a chunk, a string that outgrows its inline storage, a `\u` escape cut by a chunk, a
simple escape, a four-byte character cut by a chunk, a value under a key the type does not
declare, a nested object, whitespace, a double that needs Eisel-Lemire and is cut by a chunk, and
a literal cut by a chunk. Adding a case means editing the document or the cuts and re-recording;
the walk fails loudly on a construct it does not model.

### How the walkthrough is drawn

`Web/src/walkthrough/` is one timeline over the recording at two zoom levels: a beat per scene,
drawn finished, or a beat per *frame* of every scene. `types.ts` mirrors
`Trace/WalkthroughTrace.swift` field for field; change them together.

Four things stay on screen: the document as one cell per byte (what has arrived, what has been
consumed, what the current frame touches), the parser's state and container bits, the sink
calls with the frame stack, and the value as it is readable at that point. A step's effects land on
its last beat, so the value changes when the kernel that produced it finishes.

The sink calls and the value are one band directly under the input, above the drawing, so they stay
put while drawings change height. Most steps make no call, so the sink's side is a log of its last
few, newest first, lit on the step that made it. The value is one tile per member, each at the size
it ends at. The arrow between them lights when a call changes the value. The parser's state sits
beside the drawing.

Every group of controls carries a visible label, and the transport's icons are drawn
(`icons.tsx`), not typed: an arrowhead is one step, an arrowhead against a bar is one token.

Follow moves the input strip to the bytes the frame resolves, falling back to its
register window or the step itself. At a chunk boundary it stays on the first byte. All bytes
shows the same cells wrapped across rows. Switching views keeps the current beat.

A scene kind is one module in `scenes/`, registered in `scenes/index.ts`, supplying three things
(`lib/scene.ts`):

- `frames(scene, context)`: one `{ op, note, marks }` per frame. `op` is the instruction or
  operation as it would be written (`cmeq`, `tbl`, `umulh`); `note` is the one or two sentences
  that say what changed; `marks` are the document bytes the frame touches.
- `View`: draws everything up to and including a frame.
- `title`: the name on the scene's tab — the shipped function where there is one.

Adding a kernel to the walkthrough is: a payload struct in `WalkthroughTrace.swift`, a function in
`WalkthroughScenes.swift` that fills and verifies it, the same shape in `types.ts`, and a module
in `scenes/`.

The rules for a drawing:

- **A vector kernel is drawn as registers**: one `VectorRow` per 128-bit value, lanes aligned in
  columns so a value only moves down, and the operation between rows named for the instruction it
  is. If a step in a kernel is a real instruction, it is a row.
- **A scene steps through the kernel and every frame says what changed.** A row carries a phase:
  `future` keeps its box and draws nothing (the stack must not reflow as the animation runs),
  `now` deals its lanes in, `past` is already computed. A register that is *updated* rather than
  produced passes `changed` lanes, and an `epoch`, or React reuses the nodes and the change
  happens invisibly.
- **Every frame marks what it touches in the input**: `window` for the bytes in the register,
  `cursor` for the bytes the frame resolves to, `next` for where the parser resumes. A mark never
  reaches past the bytes that have arrived, even where a sixteen-byte load does. A scene that ran
  over the parser's buffer has no place in the document and marks nothing.
- **Things that are not registers are not drawn as ones** — a field table, a skip walk, a number's
  grammar — but they take the same three phases for the same reason.
- **One explanation gives way to the next; it is never cut to.** The stage is three slots
  (`Swap.tsx`): the title, replaced with the step; the note, with the beat; the drawing, with the
  scene. What a slot held leaves the way the walkthrough is moving while the new content comes in
  behind it, and the slot's height runs from one to the other. The change takes a share of the
  beat (`lib/swap.ts`), so it shortens as the walkthrough is played faster. Content that changes
  under the same key is updated in place: a scene stepping through its frames is one drawing.
- **On a phone the stage is one height for every step.** Below 900px the page is a single column, and
  a stage that grew and shrank with its drawing moved everything under it. The title and its tabs,
  the note and the drawing each have a fixed place there (`walkthrough.css`). A drawing sits in
  the middle of its place; one that is taller scrolls inside it, and follows the current row when it
  is stepped through (`lib/follow.ts`). A new drawing should fit in 420px at 390px wide if it can.
- **The finished drawing has to read on its own**, because the overview shows a scene only at its
  last frame.
- **A value shown as the parser's is in the recording**, or is a pure reformatting of something in
  it (hex, bits, glyphs). The site never re-runs an algorithm to produce intermediates the
  recording does not carry.
- Motion degrades under `prefers-reduced-motion` to an instant state change rather than being
  removed: the phases still differ, they stop animating between them. A slot replaces its
  content at once.

**Logic lives in plain functions, drawing in components.** Everything that decides something — the
beat list, what the tape shows at a step, each scene's frames, the throughput chart's scale, the
route — is a function with no React in it (`src/lib/`, `src/walkthrough/lib/`, each scene's
`frames`) and is unit tested. `cd Web && npm test` runs those and the React Testing Library tests
against the committed `Web/generated/walkthrough.json` rather than hand-written samples, so a
re-recorded bundle that breaks a view fails the tests rather than a browser. Where the recording
does not contain a case a scene still has to draw (a surrogate pair, Clinger's exact tier), the
test builds one by hand and says so. `scenes/scenes.test.tsx` holds every recorded scene to what
the shell assumes: every frame named, every mark inside the arrived bytes, every frame drawable.

### The benchmark charts

The charts show whole-model decoding, raw parsing, streaming time and allocations.
Decoding opens first. Each chart says what is measured and what each reader does above its numbers.
The two ways of reading a stream are named for what the app does, in place or by copy, and both
are drawn as StreamParsing. The stream charts give figures per chunk, so documents of different
sizes compare. A reader left out of a payload says why in the row.

`Web/content/benchmarks.json` is hand-authored: the payloads, in order, with the numbers and the
`PROGRESSION.md` section and tables they were copied from. `src/lib/throughput.test.ts` re-reads
those tables from the log and fails if a number in the JSON is not the one in the log. When a newer
table supersedes the cited one, update the citation and the numbers together. Twitter stays first:
it is the general-payload baseline.

### The docs

The guide (`Web/src/docs/`) shows code that is checked against its source: every snippet in
`snippets.ts` must appear verbatim in `README.md`, and the macro expansion shown is the `Basic`
snapshot in `Tests/StreamParsingMacrosTests`, so a changed expansion fails the site's tests until
the guide is updated.

The expansion (`Person.expansion.swift`) is the one listing that is not a verbatim copy. The
formatter the snapshot is printed with breaks a line in the middle of a closure and leaves others
over a hundred columns, so the site's copy sets the line breaks itself and carries comments.
`sources.test.ts` strips the comments and the layout from both and compares what is left, so the
code is still the snapshot's, token for token.

- A comment is on a line of its own and says what the code under it does, in a sentence or two.
  It goes on what a reader cannot work out from the line: a constant, an unsafe cast, a function
  that exists for the type checker. It states nothing about the library that the source or its
  comments do not.
- No line is longer than `EXPANSION_COLUMNS`, and no comment than `COMMENT_COLUMNS`: code scrolls
  sideways on a phone, a comment should not have to.

The API reference is not hand-written: `./Web/build-docs` builds one DocC
archive for the library targets from the source comments and places it at `Web/dist/api`. Run it
after `npm run build`, which empties `dist/`.
