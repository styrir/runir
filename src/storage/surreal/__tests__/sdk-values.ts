// Test-only: SDK value classes resolved from src/, so tests outside src/ compare
// against the same SDK copy the storage code loads (src/node_modules after
// `npm run setup`, the root copy otherwise).
export { DateTime, RecordId, Uuid } from "surrealdb";
