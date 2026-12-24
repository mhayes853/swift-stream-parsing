# swift-stream-parsing site

A React and Vite site. Its only other runtime dependencies are self-hosted variable fonts
(`@fontsource-variable/*`).

- **Home** (`#/`): a hero that plays the recording (`src/home/`), the parser walkthrough
  (`src/walkthrough/`), the throughput chart (`src/components/ThroughputChart.tsx`, reading
  `content/benchmarks.json`) and the install snippet.
- **Docs** (`#/docs`, `#/docs/<section>`): the guide, in `src/docs/`.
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
`src/home/demo.ts` and each scene's `frames`. `src/pages/`, `src/components/` and the scene views draw what those
functions return.

## Looks

The stylesheets hold structure; colours, fonts and corner radii are variables. One complete set of
them is a look, a file in `src/looks/`, and `src/lib/look.ts` lists the candidates. Open one with
`?look=paper` (or `blueprint`, `clean`, `terminal`, `night`), with `&theme=light` or `&theme=dark`,
or use the picker in the top bar. Adding a look is a file there, an entry in `look.ts`, the same id
in the list in `index.html`, and an import in `src/main.tsx`; `npm test` fails if any of the four
is missing or the new file leaves a variable unset.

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
