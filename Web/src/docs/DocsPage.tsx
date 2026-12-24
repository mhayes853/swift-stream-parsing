// The guide: getting started, one macro expansion, and the way into the API reference.
// `section` is the part of the route after `#/docs/`, or null at the top of the guide.
export function DocsPage({ section }: { section: string | null }) {
  return <section className="docs" aria-label="Documentation" data-section={section ?? ""} />;
}
