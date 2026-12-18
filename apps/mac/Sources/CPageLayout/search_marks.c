#include "include/CPageLayout.h"

enum { FIRST_WORD, ROW, LENGTH, POSITIONS, ROW_OR_WORD };

/// Reads a varint that ends before `end`, in SQLite's form. Returns the place after it, or 0.
static uint32_t varint(const uint8_t *page, uint32_t at, uint32_t end, uint64_t *value) {
    uint64_t result = 0;
    for (uint32_t i = 0; i < 9 && at + i < end; i++) {
        if (i == 8) { *value = result << 8 | page[at + i]; return at + 9; }
        result = result << 7 | (page[at + i] & 0x7f);
        if ((page[at + i] & 0x80) == 0) { *value = result; return at + i + 1; }
    }
    return 0;
}

int32_t search_read_leaf(const uint8_t *page, uint32_t size, search_reader *reader) {
    if (size < 4) return 0;
    const uint32_t first_row = (uint32_t)page[0] << 8 | page[1], end = (uint32_t)page[2] << 8 | page[3];
    if (end < 4 || end > size) return 0;
    // After the content come the places of the words on this page, each as the distance from the one before.
    uint32_t footer = end, word = 0, at = 4;
    uint64_t value = 0;
    if (footer < size) {
        if ((footer = varint(page, footer, size, &value)) == 0 || value < 4 || value >= end) return 0;
        word = (uint32_t)value;
    }
    int has_word = 0, has_row = 0;
    while (at < end) {
        if (word != 0 && at >= word) {
            if (at > word || (reader->expects != FIRST_WORD && reader->expects != ROW_OR_WORD)) return 0;
            // All but the first word on a page say how much they share with the one before.
            if (has_word && (at = varint(page, at, end, &value)) == 0) return 0;
            if ((at = varint(page, at, end, &value)) == 0 || value > end - at) return 0;
            at += (uint32_t)value;
            has_word = 1;
            reader->expects = ROW;
            uint32_t next = 0;
            if (footer < size) {
                if ((footer = varint(page, footer, size, &value)) == 0 || value == 0 || value >= end - word) return 0;
                next = word + (uint32_t)value;
            }
            word = next;
            continue;
        }
        const uint32_t stop = word != 0 ? word : end;
        switch (reader->expects) {
        case ROW:
        case ROW_OR_WORD:
            // The page's header says where its first row number is, unless a word comes before it.
            if (!has_word && !has_row && at != first_row) return 0;
            has_row = 1;
            if ((at = varint(page, at, stop, &value)) == 0) return 0;
            reader->expects = LENGTH;
            break;
        case LENGTH:
            if ((at = varint(page, at, stop, &value)) == 0) return 0;
            reader->entries++;
            reader->marks += value & 1;
            reader->left = value >> 1;
            reader->expects = reader->left > 0 ? POSITIONS : ROW_OR_WORD;
            break;
        case POSITIONS: {
            const uint64_t here = stop - at < reader->left ? stop - at : reader->left;
            at += (uint32_t)here;
            reader->left -= here;
            if (reader->left == 0) reader->expects = ROW_OR_WORD;
            break;
        }
        default: return 0;
        }
    }
    return word == 0 && footer == size && (first_row == 0 || (has_row && first_row < end));
}

int32_t search_is_at_end(const search_reader *reader) { return reader->expects == ROW_OR_WORD; }
