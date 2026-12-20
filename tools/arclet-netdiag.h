/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef ARCLET_NETDIAG_H
#define ARCLET_NETDIAG_H

#include <limits.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef void (*ArcletNetDiagEmit)(const char *);
typedef struct {
    char line[128];
    size_t count;
    unsigned emitted;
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
        snprintf(output, sizeof(output), "%s%u status=%lld", prefix_for_pair, (unsigned)elapsed, (long long)status);
        ++diag->emitted;
        emit(output);  /* Only constants and parsed bounded numbers, never UART text. */
        return;
    }
}

static void arclet_netdiag_feed(ArcletNetDiag *diag, const uint8_t *bytes, size_t count, ArcletNetDiagEmit emit)
{
    for (size_t i = 0; i < count && diag->emitted < 64; ++i) {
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
