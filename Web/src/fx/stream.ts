import { useSyncExternalStore } from "react";

// The rate the page's own text arrives at, for the looks that stream it in, and a count of how
// much of it has. Module state rather than context: the control that sets the rate and the text
// that obeys it are far apart in the tree.

interface Stream {
  /** Characters a second, where the reader has set it; otherwise each look's own. */
  rate: number | null;
  /** Bumped to send the page again. */
  epoch: number;
}

let stream: Stream = { rate: null, epoch: 0 };
const watchers = new Set<() => void>();
const publish = (next: Stream) => {
  stream = next;
  for (const watcher of watchers) watcher();
};
const subscribe = (watcher: () => void) => {
  watchers.add(watcher);
  return () => watchers.delete(watcher);
};

export function useStream(): Stream {
  return useSyncExternalStore(subscribe, () => stream);
}
export const setStreamRate = (rate: number | null) => publish({ ...stream, rate });
export const resendStream = () => {
  received = 0;
  publish({ ...stream, epoch: stream.epoch + 1 });
};

// Bytes of page text that have arrived. Counted outside React: it changes on every frame while
// text is arriving and only a readout cares.
let received = 0;
const meters = new Set<(bytes: number) => void>();
export function receive(bytes: number) {
  if (bytes === 0) return;
  received += bytes;
  for (const meter of meters) meter(received);
}
export function onReceived(meter: (bytes: number) => void): () => void {
  meters.add(meter);
  meter(received);
  return () => meters.delete(meter);
}
