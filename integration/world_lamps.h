// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

// Include after QRPoint. Tokens borrow spans of the immutable entity string.
typedef struct { const char *begin, *end; } QRLampToken;

static int qr_lamp_space(char c) {
    return c == ' ' || (c >= '\t' && c <= '\r');
}

// The caller has already checked the NUL terminator. Return a brace, 1 for
// a word (including quoted braces), 0 at end of input or -1 on a broken quote.
static int qr_lamp_token(const char **cursor, QRLampToken *word) {
    const char *p = *cursor;
    for (;;) {
        while (qr_lamp_space(*p)) ++p;
        if (*p != '/' || p[1] != '/') break;
        while (*p && *p != '\n' && *p != '\r') ++p;
    }
    if (!*p) return 0;
    if (*p == '{' || *p == '}') {
        *cursor = p + 1;
        return *p;
    }
    if (*p == '"') {
        word->begin = ++p;
        while (*p && *p != '"') ++p;
        if (!*p) return -1;
        word->end = p++;
    } else {
        word->begin = p;
        while (*p && !qr_lamp_space(*p) && *p != '{' && *p != '}' && *p != '"' &&
               !(*p == '/' && p[1] == '/')) ++p;
        word->end = p;
    }
    *cursor = p;
    return 1;
}

static int qr_lamp_matches(QRLampToken word, const char *lower) {
    const char *p = word.begin;
    while (p != word.end && *lower) {
        int c = *p++;
        if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
        if (c != *lower++) return 0;
    }
    return p == word.end && !*lower;
}

// Read exactly count whitespace-separated decimal components. Check bounds
// before float rounding, including nonzero digits far beyond the decimal point.
static int qr_lamp_numbers(QRLampToken word, float *out, int count,
                           unsigned limit, int allow_negative) {
    const char *p = word.begin;
    for (int i = 0; i < count; ++i) {
        while (p != word.end && qr_lamp_space(*p)) ++p;
        if (p == word.end) return 0;
        int negative = *p == '-';
        if (negative || *p == '+') ++p;
        const char *start = p;
        unsigned whole = 0;
        while (p != word.end && *p >= '0' && *p <= '9') {
            whole = whole * 10u + (unsigned)(*p++ - '0');
            if (whole > limit) return 0;
        }
        int digits = p != start;
        double value = whole;
        if (p != word.end && *p == '.') {
            ++p;
            double place = 0.1;
            while (p != word.end && *p >= '0' && *p <= '9') {
                int digit = *p++ - '0';
                digits = 1;
                if (digit && (whole == limit || (negative && !allow_negative))) return 0;
                if (place > 1e-60) {
                    value += digit * place;
                    place *= 0.1;
                }
            }
        }
        if (!digits || (negative && !allow_negative && whole)) return 0;
        if (p != word.end && !qr_lamp_space(*p)) return 0;
        out[i] = (float)(negative ? -value : value);
    }
    while (p != word.end && qr_lamp_space(*p)) ++p;
    return p == word.end;
}

// Any thread with exclusive access to out. Both buffers are borrowed for
// this call only and must not overlap. Preserve entity order and Quake units.
// Skip unsupported lights. Discard all output on -1 (syntax, size or capacity).
static int qr_map_lamps(const char *text, QRPoint *out, unsigned capacity) {
    if (!text) return 0;
    const unsigned max_bytes = 4u * 1024u * 1024u;
    unsigned length = 0;
    while (length < max_bytes && text[length]) ++length;
    if (length == max_bytes) return -1;

    enum { LAMP_CLASS, LAMP_ORIGIN, LAMP_STRENGTH, LAMP_COLOR,
           LAMP_TARGET, LAMP_STYLE, LAMP_FLAGS, LAMP_KEYS };
    const char *const names[LAMP_KEYS] = {
        "classname", "origin", "light", "_color", "target", "style", "spawnflags"
    };
    unsigned count = 0;
    QRLampToken key, value;
    for (;;) {
        int token = qr_lamp_token(&text, &key);
        if (!token) return (int)count;
        if (token != '{') return -1;
        QRLampToken fields[LAMP_KEYS] = {{0, 0}};
        int duplicate = 0;
        while ((token = qr_lamp_token(&text, &key)) != '}') {
            if (token != 1 || qr_lamp_token(&text, &value) != 1) return -1;
            for (int i = 0; i < LAMP_KEYS; ++i) {
                if (!qr_lamp_matches(key, names[i])) continue;
                if (fields[i].begin) duplicate = 1;
                fields[i] = value;
                break;
            }
        }
        if (duplicate || fields[LAMP_TARGET].begin || !fields[LAMP_ORIGIN].begin ||
            !qr_lamp_matches(fields[LAMP_CLASS], "light")) continue;

        QRPoint point = {{0, 0, 0}, 0, {1, 1, 1}, 0};
        float strength = 300, zero;
        if (!qr_lamp_numbers(fields[LAMP_ORIGIN], point.xyz, 3, 131072, 1) ||
            (fields[LAMP_STRENGTH].begin &&
             !qr_lamp_numbers(fields[LAMP_STRENGTH], &strength, 1, 131072, 0)) ||
            (fields[LAMP_COLOR].begin && !qr_lamp_numbers(fields[LAMP_COLOR], point.rgb, 3, 1, 0)) ||
            (fields[LAMP_STYLE].begin && !qr_lamp_numbers(fields[LAMP_STYLE], &zero, 1, 0, 0)) ||
            (fields[LAMP_FLAGS].begin && !qr_lamp_numbers(fields[LAMP_FLAGS], &zero, 1, 0, 0))) continue;
        if (strength <= 0) continue;
        for (int i = 0; i < 3; ++i)
            point.rgb[i] = point.rgb[i] * strength * strength * 0.25f;
        // Test the final radiance. A nonzero input can underflow to black.
        if (!(point.rgb[0] || point.rgb[1] || point.rgb[2])) continue;
        if (!out || count >= capacity) return -1;
        out[count++] = point;
    }
}
