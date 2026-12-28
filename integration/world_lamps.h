// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <math.h>
#include <stdlib.h>
#include <string.h>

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

typedef struct {
    QRLampToken name;
    float xyz[3];
    int valid;
} QRLampTarget;

typedef struct {
    QRLampTarget *data;
    unsigned count, capacity;
} QRLampIndex;

// Keep even unusable declarations so a malformed duplicate never makes
// another occurrence look unique. Each entry consumes at least 12 input bytes.
static int qr_lamp_add_name(QRLampIndex *index, QRLampToken name) {
    if (index->count == index->capacity) {
        unsigned size = index->capacity ? 2 * index->capacity : 64;
        QRLampTarget *data = realloc(index->data, size * sizeof(*data));
        if (!data) return 0;
        index->data = data;
        index->capacity = size;
    }
    index->data[index->count++] = (QRLampTarget){name, {0, 0, 0}, 0};
    return 1;
}

// Order by length first, then compare exact bytes. Merge sort bounds the
// work even for adversarial common prefixes and takes at most 20 stack levels.
static int qr_lamp_compare(QRLampToken a, QRLampToken b) {
    size_t an = a.end - a.begin, bn = b.end - b.begin;
    return an == bn ? memcmp(a.begin, b.begin, an) : an < bn ? -1 : 1;
}

static void qr_lamp_sort(QRLampTarget *data, unsigned count, QRLampTarget *temp) {
    if (count < 2) return;
    unsigned mid = count / 2;
    qr_lamp_sort(data, mid, temp);
    qr_lamp_sort(data + mid, count - mid, temp);
    unsigned left = 0, right = mid;
    for (unsigned i = 0; i < count; ++i) {
        if (right == count || (left < mid && qr_lamp_compare(data[left].name, data[right].name) <= 0))
            temp[i] = data[left++];
        else
            temp[i] = data[right++];
    }
    memcpy(data, temp, count * sizeof(*data));
}

static const QRLampTarget *qr_lamp_find(const QRLampIndex *index, QRLampToken name) {
    const char *p = name.begin;
    while (p != name.end && qr_lamp_space(*p)) ++p;
    if (p == name.end) return NULL;
    unsigned lo = 0, hi = index->count;
    while (lo < hi) {
        unsigned mid = lo + (hi - lo) / 2;
        if (qr_lamp_compare(index->data[mid].name, name) < 0) lo = mid + 1;
        else hi = mid;
    }
    if (lo == index->count) return NULL;
    const QRLampTarget *target = index->data + lo;
    if (!target->valid || qr_lamp_compare(target->name, name) ||
        (lo + 1 < index->count && !qr_lamp_compare(target[1].name, name))) return NULL;
    return target;
}

// Spot v1 stores the cone tangent in radius and an octahedral axis in
// reserved. L1 projection cancels the Euclidean normalization of the axis.
static int qr_lamp_spot(QRPoint *point, const QRLampTarget *target, QRLampToken radius) {
    float width = 64;
    if (!target || (radius.begin && !qr_lamp_numbers(radius, &width, 1, 131072, 0))) return 0;
    double x = (double)target->xyz[0] - point->xyz[0];
    double y = (double)target->xyz[1] - point->xyz[1];
    double z = (double)target->xyz[2] - point->xyz[2];
    double distance = sqrt(x*x + y*y + z*z);
    if (distance == 0) return 0;
    double tangent = width / distance;
    if (tangent < 0.001 || tangent > 1024) return 0;
    double sum = fabs(x) + fabs(y) + fabs(z);
    double u = x / sum, v = y / sum;
    if (z < 0) {
        u = (1 - fabs(y / sum)) * (x < 0 ? -1 : 1);
        v = (1 - fabs(x / sum)) * (y < 0 ? -1 : 1);
    }
    uint32_t a = (uint32_t)((u + 1) * 8191 + 0.5);
    uint32_t b = (uint32_t)((v + 1) * 8191 + 0.5);
    point->reserved = 0x40000000u | a | (b << 14);
    point->radius = (float)tangent;
    return 1;
}

static int qr_lamp_pass(const char *text, QRLampIndex *index, int collect,
                        QRPoint *out, unsigned capacity) {
    enum { LAMP_CLASS, LAMP_ORIGIN, LAMP_STRENGTH, LAMP_COLOR,
           LAMP_TARGET, LAMP_STYLE, LAMP_FLAGS, LAMP_NAME, LAMP_RADIUS, LAMP_KEYS };
    const char *const names[LAMP_KEYS] = {
        "classname", "origin", "light", "_color", "target", "style", "spawnflags",
        "targetname", "radius"
    };
    unsigned count = 0;
    QRLampToken key, value;
    for (;;) {
        int token = qr_lamp_token(&text, &key);
        if (!token) return (int)count;
        if (token != '{') return -1;
        QRLampToken fields[LAMP_KEYS] = {{0, 0}};
        unsigned duplicates = 0;
        while ((token = qr_lamp_token(&text, &key)) != '}') {
            if (token != 1 || qr_lamp_token(&text, &value) != 1) return -1;
            for (int i = 0; i < LAMP_KEYS; ++i) {
                if (!qr_lamp_matches(key, names[i])) continue;
                if (collect && i == LAMP_NAME && !qr_lamp_add_name(index, value)) return -1;
                if (fields[i].begin) duplicates |= 1u << i;
                fields[i] = value;
                break;
            }
        }
        if (collect) {
            if (!duplicates && fields[LAMP_NAME].begin && fields[LAMP_ORIGIN].begin) {
                QRLampTarget *target = &index->data[index->count - 1];
                target->valid = qr_lamp_numbers(fields[LAMP_ORIGIN], target->xyz, 3, 131072, 1);
            }
            continue;
        }
        // Ordinary points historically ignore targetname and radius.
        if (!fields[LAMP_TARGET].begin) duplicates &= (1u << LAMP_NAME) - 1;
        if (duplicates || !fields[LAMP_ORIGIN].begin ||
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
        if (fields[LAMP_TARGET].begin &&
            !qr_lamp_spot(&point, qr_lamp_find(index, fields[LAMP_TARGET]), fields[LAMP_RADIUS])) continue;
        if (!out || count >= capacity) return -1;
        out[count++] = point;
    }
}

// Any thread with exclusive access to out. Borrow both non-overlapping
// buffers for this call only. Index all names before emitting lights in
// entity order and Quake units. Discard output on -1 (syntax, size, memory
// or capacity). Individually unsupported lights consume no output slots.
static int qr_map_lamps(const char *text, QRPoint *out, unsigned capacity) {
    if (!text) return 0;
    const unsigned max_bytes = 4u * 1024u * 1024u;
    unsigned length = 0;
    while (length < max_bytes && text[length]) ++length;
    if (length == max_bytes) return -1;

    QRLampIndex index = {0};
    int result = qr_lamp_pass(text, &index, 1, NULL, 0);
    if (result == 0 && index.count > 1) {
        QRLampTarget *temp = malloc(index.count * sizeof(*temp));
        if (temp) {
            qr_lamp_sort(index.data, index.count, temp);
            free(temp);
        } else result = -1;
    }
    if (result == 0) result = qr_lamp_pass(text, &index, 0, out, capacity);
    free(index.data);
    return result;
}
