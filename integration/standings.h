// SPDX-License-Identifier: GPL-2.0-or-later
#ifndef QUADRAY_STANDINGS_H
#define QUADRAY_STANDINGS_H

#include <limits.h>
#include <string.h>

typedef struct QRStandings {
    int count, rank, score;  // One-based rank and signed score for the local player.
    int awards[6];  // Accuracy medal, impressive, excellent, gauntlet, signed frags, perfect.
    int slots[8], places[8], scores[8];  // In message order, places are one-based.
    int player;  // Local slot reported by the command, independently verified by the caller.
} QRStandings;

// Consume one space-delimited decimal field from a checked, terminated command.
static inline int qr_standings_integer(const char **cursor, int *out) {
    const char *p = *cursor;
    if (*p != ' ') return 0;
    while (*p == ' ') ++p;
    const int negative = *p == '-';
    if (negative) ++p;
    if (*p < '0' || *p > '9') return 0;

    // Accumulate below zero so INT_MIN never needs a positive counterpart.
    const int limit = negative ? INT_MIN : -INT_MAX;
    int value = 0;
    do {
        const int digit = *p++ - '0';
        if (value < limit / 10 || value * 10 < limit + digit) return 0;
        value = value * 10 - digit;
    } while (*p >= '0' && *p <= '9');
    *out = negative ? value : -value;
    *cursor = p;
    return 1;
}

// Reentrant. Borrow text through its NUL or 1024 readable bytes, whichever comes
// first. The caller owns the message and match epoch. Failure leaves out intact.
static inline int qr_standings_parse(const char *text, QRStandings *out) {
    if (!text || !out) return 0;
    int length = 0;
    while (length < 1024 && text[length]) ++length;
    if (length == 1024 || strncmp(text, "postgame", 8) != 0) return 0;
    const char *p = text + 8;
    QRStandings result;
    memset(&result, 0, sizeof result);
    if (!qr_standings_integer(&p, &result.count) || result.count < 2 || result.count > 8 ||
        !qr_standings_integer(&p, &result.player) || result.player < 0 || result.player > 7) return 0;
    for (int i = 0; i < 6; ++i) {
        if (!qr_standings_integer(&p, &result.awards[i])) return 0;
        if (i != 4 && result.awards[i] < 0) return 0;
    }
    if (result.awards[5] > 1) return 0;
    result.awards[0] = result.awards[0] >= 50;

    unsigned seen = 0;
    for (int i = 0; i < result.count; ++i) {
        int slot;
        if (!qr_standings_integer(&p, &slot) || slot < 0 || slot > 7 ||
            (seen & (1u << slot))) return 0;
        seen |= 1u << slot;
        result.slots[i] = slot;
        if (!qr_standings_integer(&p, &result.places[i]) ||
            !qr_standings_integer(&p, &result.scores[i])) return 0;
        if (i && result.scores[i] > result.scores[i - 1]) return 0;
    }
    if (*p == '\n') ++p;
    if (*p || !(seen & (1u << result.player))) return 0;

    // Each tied group shares the zero-based index of its first row and all
    // members carry the tie bit. Verify the supplied ranks before conversion.
    int first = 0;
    for (int i = 0; i < result.count; ++i) {
        if (result.scores[i] != result.scores[first]) first = i;
        const int tied = first != i ||
                         (i + 1 < result.count && result.scores[i + 1] == result.scores[i]);
        if (result.places[i] != (first | (tied ? 0x4000 : 0))) return 0;
        result.places[i] = first + 1;
        if (result.slots[i] == result.player) {
            result.rank = result.places[i];
            result.score = result.scores[i];
        }
    }
    *out = result;
    return 1;
}

// Cross-check the game module's report against the connected session.
static inline int qr_standings_match(const QRStandings *board, int player, int opponents) {
    return board && opponents >= 1 && opponents <= 7 && board->count == opponents + 1 &&
           board->player == player && board->awards[4] == board->score &&
           (!board->awards[5] || board->rank == 1);
}

/* After matching the result, resolve one optional label from the immutable
 * desktop snapshot. An ambiguous label must never invalidate a score. */
static inline int qr_standings_opponent(const QRStandings *board, const unsigned char *by_slot, int row) {
    if (!board || !by_slot || board->count < 2 || board->count > 8 ||
        row < 0 || row >= board->count) return -1;
    const int slot = board->slots[row];
    if (slot < 0 || slot >= 8 || slot == board->player) return -1;
    const int number = by_slot[slot];
    if (!number || number >= board->count) return -1;
    for (int i = 0; i < 8; ++i)
        if (i != slot && by_slot[i] == number) return -1;
    return number - 1;
}

#endif
