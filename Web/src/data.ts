/** Fetches a generated file relative to the document, so one build works from any host or subpath. */
export async function loadJSON<T>(name: string): Promise<T> {
  const response = await fetch(new URL(name, document.baseURI).href);
  if (!response.ok) {
    throw new Error(`${name}: ${response.status} ${response.statusText}`);
  }
  return (await response.json()) as T;
}
