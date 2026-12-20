#include <assert.h>
#include "arclet-netdiag.h"

static unsigned count, summaries;
static char last[128];

static void capture(const char *line)
{
    if (strncmp(line, "[netdiag]", 9) != 0) {
        assert(strncmp(line, "Guest network marker budget: ", 29) == 0);
        ++summaries;
        return;
    }
    ++count;
    snprintf(last, sizeof(last), "%s", line);
}

static void feed(ArcletNetDiag *state, const char *line)
{
    arclet_netdiag_feed(state, (const uint8_t *)line, strlen(line), capture);
}

int main(void)
{
    ArcletNetDiag state = {0};
    feed(&state, "[net] SSID=private pass=secret\n");
    feed(&state, "[netdiag] service=secrets stage=open_start elapsed_ms=1 status=0\n");
    feed(&state, "[netdiag] service=time stage=store_start elapsed_ms=1 status=0\n");
    feed(&state, "[netdiag] service=time stage=sntp_ready elapsed_ms=1 status=0 token=private\n");
    feed(&state, "[netdiag] service=time stage=sntp_ready elapsed_ms=3600001 status=0\n");
    feed(&state, "[netdiag] service=api stage=tls_error elapsed_ms=1 status=-2147483649\n");
    feed(&state, "[netdiag] service=api stage=tls_error elapsed_ms=1 status=2147483648\n");
    feed(&state, "private[netdiag] service=time stage=sntp_ready elapsed_ms=1 status=0\n");
    for (int i = 0; i < 160; ++i) {
        feed(&state, "x");
    }
    feed(&state, "[netdiag] service=time stage=sntp_ready elapsed_ms=1 status=0\n");
    const char binary[] = "[netdiag] service=time stage=sntp_ready elapsed_ms=1 status=0\0secrets\n";
    arclet_netdiag_feed(&state, (const uint8_t *)binary, sizeof(binary) - 1, capture);
    feed(&state, "[netdiag] service=time stage=host_seed elapsed_ms=1 status=0\n");
    assert(count == 0);
    feed(&state, "[netd");
    feed(&state, "iag] service=api stage=tls_error elapsed_ms=0012 status=-2147483648\r");
    assert(count == 0);
    feed(&state, "\n");
    assert(count == 1);
    assert(strcmp(last, "[netdiag] service=api stage=tls_error elapsed_ms=12 status=-2147483648") == 0);
    feed(&state, "[netdiag] service=system_store stage=verify_end elapsed_ms=120 status=1\n");
    assert(count == 2);
    assert(strcmp(last, "[netdiag] service=system_store stage=verify_end elapsed_ms=120 status=1") == 0);
    feed(&state, "[netdiag] service=system_store stage=verify_end elapsed_ms=120 status=1 path=/private\n");
    assert(count == 2);
    feed(&state, "[netdiag] service=system_store stage=blocked elapsed_ms=1 status=0\n");
    feed(&state, "[netdiag] service=system_store stage=blocked elapsed_ms=1 status=11\n");
    feed(&state, "[netdiag] service=system_store stage=blocked elapsed_ms=1 status=-1\n");
    assert(count == 2);
    feed(&state, "[netdiag] service=system_store stage=accepted elapsed_ms=1 status=0\n");
    feed(&state, "[netdiag] service=system_store stage=dequeued elapsed_ms=1 status=0\n");
    feed(&state, "[netdiag] service=system_store stage=worker_wait elapsed_ms=1 status=0\n");
    feed(&state, "[netdiag] service=system_store stage=blocked elapsed_ms=1 status=10\n");
    assert(count == 6);
    for (int i = 0; i < 10; ++i) {
        feed(&state, "[netdiag] service=system_store stage=heartbeat elapsed_ms=1 status=0\n");
        feed(&state, "[netdiag] service=system_store stage=ui_heartbeat elapsed_ms=1 status=0\n");
    }
    assert(count == 18 && state.heartbeats == 12 && state.suppressed == 8 && summaries == 4);
    feed(&state, "[netdiag] service=system_store stage=blocked elapsed_ms=1 status=1\n");
    assert(count == 19);
    for (int i = 0; i < 80; ++i) {
        feed(&state, "[netdiag] service=worker stage=store_start elapsed_ms=1 status=0\n");
    }
    assert(count == 64 && state.suppressed == 43);
    return 0;
}
