# swift-stream-parsing site

A React and Vite site with no other runtime dependencies.

- **Home** (`#/`): the parser walkthrough (`src/walkthrough/`), the throughput chart
  (`src/components/ThroughputChart.tsx`, reading `content/benchmarks.json`) and the install snippet.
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

Logic lives in `src/lib/` as plain functions with unit tests and no React in them. `src/pages/`,
`src/components/` and `src/viz/` draw what those functions return. Files in `generated/` are served as
they are and fetched with `loadJSON` from `src/data.ts`.
