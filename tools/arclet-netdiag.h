/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef ARCLET_NETDIAG_H
#define ARCLET_NETDIAG_H

#include <limits.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

enum { ARCLET_NETDIAG_ORDINARY_LIMIT = 64, ARCLET_NETDIAG_HEARTBEAT_LIMIT = 12,
       ARCLET_NETDIAG_LIFECYCLE_PER_STAGE = 4, ARCLET_NETDIAG_LIFECYCLE_STAGES = 8 };

typedef void (*ArcletNetDiagEmit)(const char *);
typedef struct {
    char line[128];
    size_t count;
    unsigned emitted, heartbeats, suppressed;
    unsigned lifecycle[ARCLET_NETDIAG_LIFECYCLE_STAGES];
    bool discard;
} ArcletNetDiag;

typedef struct {
    const char *service, *stage;
} ArcletNetDiagPair;

#define ARCLET_HTTP_STAGES(service) \
    { service, "open_start" }, { service, "open_end" }, \
    { service, "dns_failed" }, { service, "tls_error" }, \
    { service, "headers_start" }, { service, "headers_end" }, \
    { service, "body_start" }, { service, "body_end" }

static const ArcletNetDiagPair arclet_netdiag_pairs[] = {
    { "boot", "network_ready" }, { "boot", "link_start" },
    { "boot", "link_ready" }, { "boot", "link_failed" },
    { "time", "sntp_start" }, { "time", "sntp_wait" },
    { "time", "sntp_ready" }, { "time", "sntp_timeout" },
    { "worker", "store_queued" }, { "worker", "update_queued" },
    { "worker", "store_start" }, { "worker", "store_end" },
    { "worker", "update_start" }, { "worker", "update_end" },
    ARCLET_HTTP_STAGES("http"), { "http", "redirect" },
    ARCLET_HTTP_STAGES("api"),
    { "system_store", "queued" }, { "system_store", "wait_slot" },
    { "system_store", "slot_ready" }, { "system_store", "worker_start" },
    { "system_store", "worker_end" }, { "system_store", "download_start" },
    { "system_store", "download_end" }, { "system_store", "verify_start" },
    { "system_store", "verify_end" },
    { "system_store", "accepted" },
    { "system_store", "dequeued" },
    { "system_store", "worker_wait" },
    { "system_store", "heartbeat" },
    { "system_store", "ui_heartbeat" },
    { "system_store", "blocked" },
};
#undef ARCLET_HTTP_STAGES

static bool arclet_netdiag_uint(const char **cursor, uint32_t limit, uint32_t *out)
{
    const char *p = *cursor;
    uint32_t value = 0;
    if (*p < '0' || *p > '9') {
        return false;
    }
    do {
        uint32_t digit = (unsigned)(*p++ - '0');
        if (value > (limit - digit) / 10) {
            return false;
        }
        value = value * 10 + digit;
    } while (*p >= '0' && *p <= '9');
    *out = value;
    *cursor = p;
    return true;
}

/* Keep a separate per-stage allowance: a flood of HTTP samples, heartbeats,
 * or repeated early install markers cannot consume completion evidence. */
static unsigned arclet_netdiag_lifecycle_slot(const ArcletNetDiagPair *pair)
{
    static const char *const stages[ARCLET_NETDIAG_LIFECYCLE_STAGES] = {
        "queued", "accepted", "dequeued", "worker_start",
        "download_start", "download_end", "verify_end", "worker_end",
    };
    if (strcmp(pair->service, "system_store") == 0) {
        for (unsigned i = 0; i < ARCLET_NETDIAG_LIFECYCLE_STAGES; ++i) {
            if (strcmp(pair->stage, stages[i]) == 0) {
                return i;
            }
        }
    }
    return ARCLET_NETDIAG_LIFECYCLE_STAGES;
}

static void arclet_netdiag_line(ArcletNetDiag *diag, ArcletNetDiagEmit emit)
{
    const char *p = diag->line;
    static const char prefix[] = "[netdiag] service=";
    char prefix_for_pair[96], output[128];
    if (strncmp(p, prefix, sizeof(prefix) - 1) != 0) {
        return;
    }
    for (size_t i = 0; i < sizeof(arclet_netdiag_pairs) / sizeof(*arclet_netdiag_pairs); ++i) {
        const ArcletNetDiagPair *pair = &arclet_netdiag_pairs[i];
        int n = snprintf(prefix_for_pair, sizeof(prefix_for_pair), "%s%s stage=%s elapsed_ms=",
                         prefix, pair->service, pair->stage);
        if (n <= 0 || (size_t)n >= sizeof(prefix_for_pair) || strncmp(p, prefix_for_pair, n) != 0) {
            continue;
        }
        const char *v = p + n;
        uint32_t elapsed, magnitude;
        if (!arclet_netdiag_uint(&v, 3600000, &elapsed) || strncmp(v, " status=", 8) != 0) {
            return;
        }
        v += 8;
        bool negative = *v == '-';
        v += negative;
        if (!arclet_netdiag_uint(&v, negative ? UINT32_C(2147483648) : INT32_MAX, &magnitude) || *v) {
            return;
        }
        int64_t status = negative ? -(int64_t)magnitude : magnitude;
        bool store = strcmp(pair->service, "system_store") == 0;
        if (store && strcmp(pair->stage, "blocked") == 0 && (status < 1 || status > 10)) {
            return;
        }
        bool heartbeat = store && (strcmp(pair->stage, "heartbeat") == 0 || strcmp(pair->stage, "ui_heartbeat") == 0);
        unsigned slot = arclet_netdiag_lifecycle_slot(pair);
        bool critical = slot < ARCLET_NETDIAG_LIFECYCLE_STAGES;
        if ((critical && diag->lifecycle[slot] >= ARCLET_NETDIAG_LIFECYCLE_PER_STAGE)
                || (!critical && diag->emitted >= ARCLET_NETDIAG_ORDINARY_LIMIT)
                || (heartbeat && diag->heartbeats >= ARCLET_NETDIAG_HEARTBEAT_LIMIT)) {
            if (diag->suppressed < 1024) {
                unsigned n = ++diag->suppressed;
                if ((n & (n - 1)) == 0) {
                    snprintf(output, sizeof(output), "Guest network marker budget: at least %u allowlisted markers suppressed", n);
                    emit(output);
                }
            }
            return;
        }
        diag->heartbeats += heartbeat;
        snprintf(output, sizeof(output), "%s%u status=%lld", prefix_for_pair, (unsigned)elapsed, (long long)status);
        if (critical) {
            ++diag->lifecycle[slot];
        } else {
            ++diag->emitted;
        }
        emit(output);  /* Only constants and parsed bounded numbers, never UART text. */
        return;
    }
}

static void arclet_netdiag_feed(ArcletNetDiag *diag, const uint8_t *bytes, size_t count, ArcletNetDiagEmit emit)
{
    for (size_t i = 0; i < count; ++i) {
        uint8_t c = bytes[i];
        if (c == '\n') {
            if (!diag->discard) {
                if (diag->count && diag->line[diag->count - 1] == '\r') {
                    --diag->count;
                }
                diag->line[diag->count] = 0;
                arclet_netdiag_line(diag, emit);
            }
            diag->count = 0;
            diag->discard = false;
        } else if (!diag->discard) {
            if (diag->count == sizeof(diag->line) - 1 ||
                ((c < 32 || c > 126) && c != '\r')) {
                diag->discard = true;
            } else {
                diag->line[diag->count++] = (char)c;
            }
        }
    }
}
#endif
