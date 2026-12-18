#ifndef CPAGELAYOUT_H
#define CPAGELAYOUT_H

#include <stdint.h>

// Which bytes of an SQLite page hold nothing, by the documented file format (sqlite.org/fileformat2.html).
// Pure functions on bytes: they read no file and know nothing of other pages. A page must have no reserved
// bytes at its end. `number` is the page's number, because page 1 starts with the file's header.

/// A row or index entry that continues on overflow pages.
typedef struct {
    int64_t rowid;       // for a row of a table; 0 for an index entry
    uint64_t length;     // of the whole entry
    uint32_t local;      // how much of it is on this page
    uint32_t offset;     // where it starts on this page
    uint32_t next;       // the first overflow page
    int32_t is_table;
} page_long_entry;

typedef struct {
    int32_t unused;      // bytes that hold nothing
    int32_t blocks;      // free blocks; the first four bytes of each are in use
    int32_t stale;       // unused bytes that are not zero
} page_usage;

/// Copies a page of a table or an index to `cleared` with every unused byte set to zero, and lists its long
/// entries. Returns their number, or -1 if the page's accounting is not exact: then nothing in `cleared` counts.
/// `entries` must have room for `size / 4`.
int32_t page_clear(const uint8_t *page, uint32_t number, uint32_t size, uint8_t *cleared, page_long_entry *entries, page_usage *usage);

/// True if `after` differs from `before` only in bytes that hold nothing, and only by their being zero now.
int32_t page_is_only_cleared(const uint8_t *before, const uint8_t *after, uint32_t number, uint32_t size);

/// The same for a page whose first `used` bytes are all it holds.
int32_t page_is_only_cut(const uint8_t *before, const uint8_t *after, uint32_t used, uint32_t size);

/// True if every byte from `start` on is zero.
int32_t page_is_zero(const uint8_t *page, uint32_t start, uint32_t size);

/// Adds an index page of the free list, and the pages it lists, to `map`, a bit for each page. Returns how many it
/// lists, or -1 if that is not a sound free-list page: a page out of range, listed twice, or the `lock` page.
int64_t page_add_free(const uint8_t *page, uint32_t number, uint32_t size, uint64_t *map, uint32_t pages, uint32_t lock);

/// Reads a part of an FTS5 index page by page, by the format in FTS5's source ("Segment leaves"). Start with zeros.
typedef struct {
    int32_t expects;     // what comes next, in or after the page read last
    uint64_t left;       // positions still to come for the current entry
    uint64_t entries;    // a word in a row, also one that is marked as deleted
    uint64_t marks;      // of them, marked as deleted
} search_reader;

/// Reads the next leaf page. False if it is not exactly as the format says. Only for tables with `detail=full`.
int32_t search_read_leaf(const uint8_t *page, uint32_t size, search_reader *reader);

/// True if a part may end where the reader is.
int32_t search_is_at_end(const search_reader *reader);

#endif
