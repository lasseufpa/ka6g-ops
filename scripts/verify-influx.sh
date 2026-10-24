#!/usr/bin/env bash
# Gate: is InfluxDB accepting writes from the KPM xApp?
#
# WHY THIS LAYER EXISTS
# ---------------------
# InfluxDB is not "just a dashboard store" in this testbed: it is the xApp's
# write target, and therefore a real dependency of the xApp gate. When the
# storage engine stalls, the KPM xApp keeps receiving and decoding indications
# — every indication-path signal stays green — but each write returns
#
#   HTTP 500 {"code":"internal error",
#             "message":"unexpected error writing points to database: timeout"}
#
# Live example (2026-10-24): a SINGLE-point write took 20 s and returned that
# 500 while the host disk was idle and the WAL did not grow by a byte, i.e. the
# shard's write path was wedged. Reads still worked, so the SDL/e2mgr/KPM
# subscription gates were all healthy. verify-xapp.sh used to report that as
# `gate:xapp-health`; remediation then restarted the xApp three times, spent
# its budget, and left the loop red forever. The xApp was never the fault.
#
# The probe is READ-ONLY. It samples InfluxDB's own Prometheus counters twice
# and compares the DELTA, so no probe point is ever written.
#
# Primary signal: storage_writer_timeouts — the storage engine's own count of
# writes it abandoned after --storage-write-timeout (10 s). This is what makes
# the gate reliable: the xApp's client gives up at 10 s, while the server takes
# ~20 s to return its HTTP 500, so the xApp's failures often never reach the
# HTTP counters. Measured on the wedged instance: +8 storage_writer_timeouts
# in 25 s (one per xApp write) versus 1 counted HTTP abort.
#
# Verdict: healthy
#          gate:influx-deps   the namespace / StatefulSet / pod is not ready
#          gate:influx-write  writes are being aborted or are taking >10 s
#          unknown            the metrics endpoint could not be read
#
# Standalone:  ./verify-influx.sh
# Composable:  . ./verify-influx.sh && influx_gate

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

influx_gate() {
    require_kubectl || { echo "$V_UNKNOWN"; return; }

    if ! ns_exists "$NS_DB"; then
        log_err "namespace '$NS_DB' does not exist — InfluxDB is not deployed"
        echo "$V_GATE_INFLUX_DEPS"
        return
    fi

    if ! influx_sts_ready "$NS_DB" "$INFLUXDB_STS"; then
        log_err "StatefulSet $NS_DB/$INFLUXDB_STS has no ready replica"
        kubectl -n "$NS_DB" get pods -o wide >&2 2>/dev/null
        echo "$V_GATE_INFLUX_DEPS"
        return
    fi
    log "InfluxDB StatefulSet $NS_DB/$INFLUXDB_STS is ready"

    # Restart history is the difference between "this instance has been
    # wedged for days" and "it just came up". Report-only detail.
    local pod restarts
    pod=$(find_pod "$NS_DB" "$INFLUXDB_STS")
    if [ -n "$pod" ]; then
        restarts=$(kubectl -n "$NS_DB" get pod "$pod" \
            -o jsonpath='{.status.containerStatuses[*].restartCount}' 2>/dev/null)
        log "InfluxDB pod: $pod (container restarts: ${restarts:-unknown})"
    fi

    # --- two samples, judge the delta -------------------------------------
    #
    # The storage engine's own timeout counter is the primary signal. The HTTP
    # counters are kept as corroboration, but they are NOT sufficient on their
    # own: the xApp's client gives up at 10 s, while the server takes ~20 s to
    # return its 500, so the client-side failures often never appear in the
    # HTTP 500 counter (observed live: 1 abort in 20 s while every xApp write
    # was failing, versus +8 storage_writer_timeouts in 25 s).
    local m1 m2 f1 f2 s1 s2 t1 t2 ok1 ok2 df ds dt dok
    if ! m1=$(influx_metrics); then
        log_err "cannot read ${INFLUXDB_URL}/metrics"
        echo "$V_UNKNOWN"
        return
    fi
    f1=$(influx_write_failures "$m1")
    s1=$(influx_slow_writes "$m1")
    t1=$(influx_writer_timeouts "$m1")
    ok1=$(influx_storage_counter "$m1" storage_writer_ok_points_count)
    log "write counters: engine_timeouts=${t1} http_aborts=${f1} over10s=${s1} ok_points=${ok1}; sampling ${INFLUX_PROBE_SECONDS}s"

    sleep "$INFLUX_PROBE_SECONDS"

    if ! m2=$(influx_metrics); then
        log_err "cannot read ${INFLUXDB_URL}/metrics on the second sample"
        echo "$V_UNKNOWN"
        return
    fi
    f2=$(influx_write_failures "$m2")
    s2=$(influx_slow_writes "$m2")
    t2=$(influx_writer_timeouts "$m2")
    ok2=$(influx_storage_counter "$m2" storage_writer_ok_points_count)

    df=$(( f2 - f1 ))
    ds=$(( s2 - s1 ))
    dt=$(( t2 - t1 ))
    dok=$(( ok2 - ok1 ))
    # A counter reset (pod restart) makes the delta negative; treat it as
    # "no evidence in this window" rather than as a pass or a failure.
    [ "$df" -lt 0 ] && { log_warn "http-abort counter went backwards (restart?) — ignoring this sample"; df=0; }
    [ "$ds" -lt 0 ] && { log_warn "slow-write counter went backwards (restart?) — ignoring this sample"; ds=0; }
    [ "$dt" -lt 0 ] && { log_warn "engine-timeout counter went backwards (restart?) — ignoring this sample"; dt=0; }

    log "delta in ${INFLUX_PROBE_SECONDS}s: engine_timeouts=${dt} http_aborts=${df} over10s=${ds} ok_points=${dok} (threshold=${INFLUX_WRITE_FAIL_THRESHOLD})"
    if [ "$PROBE" = "1" ]; then
        printf '%s\n' "$m2" \
            | grep -E '^(storage_writer_(timeouts|ok_points_count|err_points_count|req_points_count))|http_api_request_duration_seconds_bucket\{.*path="/api/v2/write"' \
            | tail -n 16 >&2
    fi

    if [ "$dt" -ge "$INFLUX_WRITE_FAIL_THRESHOLD" ] || [ "$df" -ge "$INFLUX_WRITE_FAIL_THRESHOLD" ] || [ "$ds" -ge "$INFLUX_WRITE_FAIL_THRESHOLD" ]; then
        log_err "InfluxDB is aborting or stalling writes (engine_timeouts=${dt}, http_aborts=${df}, over10s=${ds} in ${INFLUX_PROBE_SECONDS}s)"
        log_err "  the storage engine's --storage-write-timeout is 10s by default;"
        log_err "  reads still work, so this looks like a wedged shard write path."
        log_err "  candidates: restart $NS_DB/$INFLUXDB_STS (clears it, replays the WAL),"
        log_err "  or raise INFLUXD_STORAGE_WRITE_TIMEOUT if the disk is genuinely slow."
        echo "$V_GATE_INFLUX_WRITE"
        return
    fi

    log "write path is accepting points (no aborted/slow writes in the probe window)"
    echo "$V_HEALTHY"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    influx_gate | { read -r v; verdict "$v"; }
fi
