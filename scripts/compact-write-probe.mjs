// Preloaded only by verify-runir's isolated compact replay. Count successful
// shortlists, never attempts that were later discarded by a concurrent write.
import { CompactWriteIndex } from "../src/storage/surreal/compact-write-index.ts";

const lookup = CompactWriteIndex.prototype.lookup;
CompactWriteIndex.prototype.lookup = async function (...args) {
  const result = await lookup.apply(this, args);
  if (args[2].cutoff !== undefined) console.log(result === undefined ? "compact-replay miss" : "compact-replay hit");
  return result;
};
