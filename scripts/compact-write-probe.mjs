// Preloaded only by verify-runir's isolated compact replay. Count the initial
// shortlist once. A retry after starting a scan is already a miss.
import { CompactWriteIndex } from "../src/storage/surreal/compact-write-index.ts";

const lookup = CompactWriteIndex.prototype.lookup;
CompactWriteIndex.prototype.lookup = async function (...args) {
  const result = await lookup.apply(this, args);
  if (args[2].cutoff !== undefined && args[6] !== false) console.log(result === undefined ? "compact-replay miss" : "compact-replay hit");
  return result;
};
