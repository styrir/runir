import { cfg } from "../src/app/runtime.js";
import { convertEmbeddedVectors } from "../src/storage/service-storage.js";

const format = process.argv[2];
if ((format !== "binary" && format !== "arrays") || process.argv.length !== 3) {
  throw Error("Usage: npm run storage:vectors -- binary|arrays");
}
try {
  const rows = await convertEmbeddedVectors(cfg.surrealdb, format);
  console.log(JSON.stringify({ format, rows }));
} catch {
  console.error("Vector conversion failed. Keep the service stopped and check the storage binding and offline backup before retrying.");
  process.exitCode = 1;
}
