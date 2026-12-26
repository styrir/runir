# Compact vector lookup on new writes

A contiguous Float64 index reduced warm write time in this synthetic run.
It still visits every eligible vector. The speedup comes from reading
contiguous memory and fetching only the likely winners from the database.

## Reproduce the historical prototype

Check out `f867911d` for these figures. Later revisions changed the service
query that this prototype imports. For the shipped implementation and the
pinned `6197583d` comparison, use [service verification](embedded-write-verification.md).

Use a disposable checkout with Node 26.15.1 on Apple silicon. The second
install supplies the pinned embedded engine. No service, credentials,
real records or embedding model are needed.

```sh
npm ci --include=dev --ignore-scripts --no-audit --no-fund
npm ci --prefix src --include=optional --ignore-scripts --no-audit --no-fund
node --expose-gc --import tsx scripts/measure-compact-writes.mjs
```

The [benchmark](../../scripts/measure-compact-writes.mjs) compares the indexed
write query at `6197583d` with a prototype in the same process, using the
service schema on a private in-memory database. It emits JSON lines. Each
median below uses nine samples after one warm-up per condition. Lookups
alternate order. The baseline writes run first for the 72-hour window and
second for the wide window. Both arms start with the same rows.

## Results

| Rows | Hours | Baseline lookup | Compact lookup | Baseline write | Compact write | Baseline write CPU | Compact write CPU |
|---:|---:|---:|---:|---:|---:|---:|---:|
| 1,000 | 72 | 3.50 | 1.94 | 5.33 | 4.13 | 5.99 | 5.28 |
| 1,000 | 7,200 | 10.65 | 2.24 | 12.87 | 4.56 | 13.70 | 4.80 |
| 7,000 | 72 | 7.81 | 2.13 | 10.54 | 4.26 | 11.07 | 4.41 |
| 7,000 | 7,200 | 67.67 | 7.12 | 68.14 | 9.17 | 73.09 | 9.37 |
| 50,000 | 72 | 46.30 | 5.58 | 49.05 | 7.26 | 51.64 | 7.43 |
| 50,000 | 7,200 | 450.59 | 38.21 | 465.90 | 40.60 | 499.27 | 40.87 |

Times are milliseconds. The 72-hour window admits about 8% of the seeded
rows by creation or update time. The 7,200-hour window admits them all.
Lookup includes hydration and database rescoring. Write includes lookup,
arbitration and insertion, plus reading the committed vector and adding
it to the compact index in the prototype. Both arms use precomputed,
seeded 768-dimensional vectors. HTTP and model time are excluded.

| Rows | Build (ms) | Typed buffers (MiB) |
|---:|---:|---:|
| 1,000 | 85.1 | 5.9 |
| 7,000 | 483.8 | 41.2 |
| 50,000 | 3443.6 | 293.8 |

Build time is separate from warm timings. Buffer sizes count the Float64
vectors, norms, timestamps and ten spare slots. IDs and other JS objects
cost extra. Reported heap and RSS deltas also include the database, garbage
collection and background work, so they cannot isolate index memory.

## Correctness and limits

The script checks all 60 paired lookups for identical ordered candidates,
scores and decisions. It checks all 120 writes create records, reads back
the last insertion in each compact run and verifies an exact repeat would
skip. Six identical vectors exercise a tie across the five-result cutoff.
An ambiguous cutoff falls back to exhaustive database scoring. The gap
tolerance is a heuristic for these inputs, with no numerical guarantee for
arbitrary embeddings.

This benchmark owns a single user and scope with no concurrent changes.
It pays to maintain the existing database indexes in both arms. Results
do not establish a safe production cache. A service implementation would
need a consistent snapshot, partition isolation, atomic updates and erasure
on changes including Forget, and a way to discard stale state after restore
or restart. Use the authoritative query whenever freshness is uncertain.
