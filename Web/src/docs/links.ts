// Where `Web/build-docs` puts the DocC archive, relative to the site's own index.html.
export const API_REFERENCE_URL = "./api/documentation/";

export const MODULES = [
  { name: "StreamParsing", contents: "the macros; re-exports StreamParsingCore" },
  { name: "StreamParsingCore", contents: "streams, parser, partials and streaming collections" },
  { name: "StreamParsingMacroSupport", contents: "code generation for macros built on this one" }
].map((module) => ({ ...module, url: `${API_REFERENCE_URL}${module.name.toLowerCase()}/` }));
