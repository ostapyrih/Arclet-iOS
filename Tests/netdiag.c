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
    assert(count == 67 && state.suppressed == 40);
    FILE *fixture = fopen("Tests/Fixtures/store-acceptance-50658791398-prefix.txt", "r");
    assert(fixture);
    count = summaries = 0;
    state = (ArcletNetDiag){0};
    char row[128];
    while (fgets(row, sizeof(row), fixture)) {
        feed(&state, row);
    }
    assert(!ferror(fixture));
    fclose(fixture);
    assert(count == 64);
    assert(state.lifecycle[0] == 1 && state.lifecycle[1] == 1);
    // Fill the now-independent remaining ordinary space and flood one stage.
    for (unsigned n = 0; n < 128; ++n) {
        feed(&state, "[netdiag] service=http stage=open_start elapsed_ms=1 status=0\n");
        feed(&state, "[netdiag] service=system_store stage=dequeued elapsed_ms=1 status=0\n");
        feed(&state, "[netdiag] service=system_store stage=verify_end elapsed_ms=1 status=0 path=private\n");
    }
    assert(state.emitted == 64 && count == 70);
    assert(state.lifecycle[2] == 4 && state.lifecycle[6] == 0);
    feed(&state, "[netdiag] service=system_store stage=worker_start elapsed_ms=10 status=0\n");
    feed(&state, "[netdiag] service=system_store stage=download_start elapsed_ms=20 status=0\n");
    feed(&state, "[netdiag] service=system_store stage=download_end elapsed_ms=30 status=200\n");
    feed(&state, "[netdiag] service=system_store stage=verify_end elapsed_ms=40 status=0\n");
    feed(&state, "[netdiag] service=system_store stage=worker_end elapsed_ms=50 status=0\n");
    assert(count == 75 && state.lifecycle[3] == 1 && state.lifecycle[4] == 1 &&
           state.lifecycle[5] == 1 && state.lifecycle[6] == 1 && state.lifecycle[7] == 1);
    assert(strcmp(last, "[netdiag] service=system_store stage=worker_end elapsed_ms=50 status=0") == 0);
    return 0;
}
