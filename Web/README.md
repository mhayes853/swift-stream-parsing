# swift-stream-parsing site

A React and Vite site. Its only other runtime dependencies are self-hosted fonts
(`@fontsource*`).

- **Home** (`#/`): a hero that plays the recording (`src/home/`, `src/flow/`), the parser walkthrough
  (`src/walkthrough/`) and the benchmark charts (`src/components/ThroughputChart.tsx`, reading
  `content/benchmarks.json`).
- **Docs** (`#/docs`, `#/docs/<section>`): the guide, in `src/docs/`. Nothing on the site links
  to it for now.
- **API reference**: a DocC archive that `./Web/build-docs` builds beside the site. The link to it is
  `API_REFERENCE_URL` in `src/docs/links.ts`.

```sh
cd Web
npm install
npm run dev      # local server
npm test         # unit and component tests
npm run build    # type-check, then build into dist/
```

The build uses relative URLs, so `dist/` can be served from any path.

## Layout

Logic lives in plain functions with unit tests and no React in them: `src/lib/`, `src/walkthrough/lib/`,
`src/home/demo.ts`, `src/flow/course.ts`, `src/flow/pour.ts` and each scene's `frames`. `src/pages/`, `src/components/` and the scene views draw what those
functions return.

## Benchmark results

The home page compares whole-model decoding, raw parsing, streaming time and
allocation counts. Keep Twitter first in `content/benchmarks.json`. Each array follows the column
order in `decoders`, `parsers` or `consumers`, which name the log's columns. `src/lib/throughput.ts`
gives each column the name and description the page shows. A payload without a `raw` array is left out
of that view. A stream's `time` and `allocations` are per chunk. Where a reader was not run, the log
has a dash, the array has `null` and `omitted` gives the reason. When refreshing the results, update
the table names, section and revision together. The revision links to the benchmark methodology at the time of the run.
`src/lib/throughput.test.ts` checks all four tables against `PROGRESSION.md`.

## The look

`src/flow/` holds the site's variables (`tokens.css`), the rules that go with them (`look.css`) and
the parts that draw the river: the hero's illustration and demo, the backdrop and the divider
between sections. It is designed in dark and has a light scheme, chosen by the button in the top bar
or with `?theme=light`. `npm test` fails if a variable is read and not set, or set and not read.
Text that arrives and the scroll speed are in `src/fx/`.

## The walkthrough's recording

`generated/walkthrough.json` is the only generated file, and it is committed. It is recorded by
running the shipped parser:

```sh
./Web/generate   # from the repository root; needs a Swift toolchain
```

Run it after changing the parser or the recorder in `Sources/StreamParsingSiteTool`. It fails if
any step of the recording disagrees with what the parser did. `src/walkthrough/types.ts` mirrors
the recorder's `WalkthroughTrace.swift`.

A link can open the walkthrough at a step: `?step=38&scene=0`, and `&frame=3` to open it stepped
in to that frame.

## The API reference

```sh
npm run build                 # empties dist/
../Web/build-docs             # then adds dist/api
```

Pass the hosting path when the site is not served from the root:
`./Web/build-docs swift-stream-parsing/api`.
