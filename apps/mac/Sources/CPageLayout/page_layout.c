#include "include/CPageLayout.h"
#include <string.h>

static uint32_t big2(const uint8_t *p) { return (uint32_t)p[0] << 8 | p[1]; }
static uint32_t big4(const uint8_t *p) { return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3]; }

/// Reads a varint that must end before `end`. Returns its length, or 0.
static uint32_t varint(const uint8_t *p, const uint8_t *end, uint64_t *value) {
    uint64_t result = 0;
    for (uint32_t i = 0; i < 9 && p + i < end; i++) {
        if (i == 8) { *value = result << 8 | p[i]; return 9; }
        result = result << 7 | (p[i] & 0x7f);
        if ((p[i] & 0x80) == 0) { *value = result; return i + 1; }
    }
    return 0;
}

/// Marks `count` bytes as used. False if one of them already was, or lies outside the page.
static int use(uint8_t *used, uint32_t size, uint32_t start, uint32_t count) {
    if (start > size || count > size - start) return 0;
    if (memchr(used + start, 1, count) != 0) return 0;
    memset(used + start, 1, count);
    return 1;
}

/// Fills `used` with a 1 for each byte in use. Returns the number of long entries, or -1.
static int32_t map(const uint8_t *page, uint32_t number, uint32_t size, uint8_t *used, page_long_entry *entries, int32_t *blocks) {
    const uint32_t start = number == 1 ? 100 : 0;
    const uint8_t type = page[start];
    if (type != 2 && type != 5 && type != 10 && type != 13) return -1;
    const int is_interior = type == 2 || type == 5, is_table = type == 5 || type == 13;
    const uint32_t header = start + (is_interior ? 12 : 8), cells = big2(page + start + 3);
    uint32_t content = big2(page + start + 5);
    if (content == 0) content = 65536;
    if (content > size || header + 2 * cells > content) return -1;
    memset(used, 0, size);
    memset(used, 1, header + 2 * cells);

    // How much of an entry stays on its page: "B-tree Cell Format" in the file format.
    const uint32_t most = is_table ? size - 35 : (size - 12) * 64 / 255 - 23, least = (size - 12) * 32 / 255 - 23;
    int32_t count = 0;
    for (uint32_t i = 0; i < cells; i++) {
        const uint32_t at = big2(page + header + 2 * i);
        if (at < content || at + 4 > size) return -1;
        const uint8_t *cell = page + at, *end = page + size, *p = cell;
        if (is_interior) p += 4;
        uint64_t length = 0, rowid = 0;
        uint32_t step;
        if (type != 5) {
            if ((step = varint(p, end, &length)) == 0 || length > 0x7fffffff) return -1;
            p += step;
        }
        if (is_table) {
            if ((step = varint(p, end, &rowid)) == 0) return -1;
            p += step;
        }
        uint64_t total = (uint64_t)(p - cell);
        if (type != 5) {
            uint64_t local = length;
            if (length > most) {
                const uint64_t rest = least + (length - least) % (size - 4);
                local = rest <= most ? rest : least;
                if (total + local + 4 > size - at) return -1;
                if (entries) entries[count] = (page_long_entry){ (int64_t)rowid, length, (uint32_t)local, at + (uint32_t)total, big4(p + local), is_table };
                count++;
                total += 4;
            }
            total += local;
        }
        if (total < 4) total = 4;
        if (total > size - at || !use(used, size, at, (uint32_t)total)) return -1;
    }

    int32_t found = 0;
    uint32_t inside = 0;
    for (uint32_t block = big2(page + start + 1), previous = 0; block != 0; ) {
        if (block < content || block <= previous || block + 4 > size) return -1;
        const uint32_t next = big2(page + block), length = big2(page + block + 2);
        if (length < 4 || !use(used, size, block, length)) return -1;
        inside += length;
        previous = block;
        block = next;
        found++;
    }
    // What is left between the entries has to be what the header says. SQLite's own check asks the same.
    uint32_t fragments = 0;
    for (uint32_t i = content; i < size; i++) fragments += !used[i];
    if (fragments != page[start + 7]) return -1;
    // Of a free block only its own four bytes are in use.
    if (inside > 0) {
        for (uint32_t block = big2(page + start + 1); block != 0; block = big2(page + block)) {
            memset(used + block + 4, 0, big2(page + block + 2) - 4);
        }
    }
    if (blocks) *blocks = found;
    return count;
}

int32_t page_clear(const uint8_t *page, uint32_t number, uint32_t size, uint8_t *cleared, page_long_entry *entries, page_usage *usage) {
    uint8_t used[65536];
    int32_t blocks = 0;
    const int32_t count = map(page, number, size, used, entries, &blocks);
    if (count < 0) return -1;
    int32_t unused = 0, stale = 0;
    for (uint32_t i = 0; i < size; i++) {
        unused += !used[i];
        stale += !used[i] && page[i] != 0;
        cleared[i] = used[i] ? page[i] : 0;
    }
    *usage = (page_usage){ unused, blocks, stale };
    return count;
}

int32_t page_is_only_cleared(const uint8_t *before, const uint8_t *after, uint32_t number, uint32_t size) {
    uint8_t first[65536], second[65536];
    // The result must also read as the same page: the same entries in the same places.
    if (map(before, number, size, first, 0, 0) < 0 || map(after, number, size, second, 0, 0) < 0) return 0;
    if (memcmp(first, second, size) != 0) return 0;
    for (uint32_t i = 0; i < size; i++) {
        if (after[i] != before[i] && (first[i] || after[i] != 0)) return 0;
    }
    return 1;
}

int32_t page_is_only_cut(const uint8_t *before, const uint8_t *after, uint32_t used, uint32_t size) {
    return used <= size && memcmp(before, after, used) == 0 && page_is_zero(after, used, size);
}

int32_t page_is_zero(const uint8_t *page, uint32_t start, uint32_t size) {
    uint8_t any = 0;
    for (uint32_t i = start; i < size; i++) any |= page[i];
    return any == 0;
}

int64_t page_add_free(const uint8_t *page, uint32_t number, uint32_t size, uint64_t *map, uint32_t pages, uint32_t lock) {
    const uint32_t listed = big4(page + 4);
    if (listed > size / 4 - 2) return -1;
    for (uint32_t i = 0; i <= listed; i++) {
        const uint32_t free = i == 0 ? number : big4(page + 4 + 4 * i);
        if (free < 2 || free > pages || free == lock) return -1;
        uint64_t *word = &map[free / 64];
        const uint64_t bit = (uint64_t)1 << (free % 64);
        if (*word & bit) return -1;
        *word |= bit;
    }
    return listed;
}
