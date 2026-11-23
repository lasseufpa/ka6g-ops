#!/usr/bin/env bash
# Gate: is the KPM xApp receiving, processing, and persisting E2 indications?
#
# The last hop of the chain. A healthy RIC + gNB with an xApp that never
# subscribed looks identical at every other layer: all pods Ready, no metrics
# in InfluxDB. This gate is the only place that shows it.
#
# Verdict: healthy | skipped | gate:deps | gate:xapp-sub | gate:xapp-health
#          gate:xapp-influx | unknown
#
# `skipped` means "this check does not apply yet": the xApp has existed for less
# than XAPP_HEALTH_MIN_AGE, so it cannot have flushed a health record and an
# empty window would be measuring its age rather than its health. It is checked
# only after the init-failure and subscription checks, so neither of those is
# masked by a young pod.
#
# gate:xapp-influx is deliberately NOT "the xApp is broken": the indication
# path progressed (received -> decoded -> records -> values) but the points did
# not land in InfluxDB. The write target owns that state, so remediate.sh
# restarts the DB for it and leaves the xApp's restart budget alone.
#
# Standalone:  ./verify-xapp.sh
# Composable:  . ./verify-xapp.sh && xapp_gate

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

xapp_health_records() {
    awk '
        {
            for (i = 1; i <= NF; i++) {
                marker = $i
                sub(/^"/, "", marker)
                if (marker != "XAPP_HEALTH") {
                    continue
                }

                status = node = indications = decoded = records = values = ""
                influx_ok = influx_failed = empty = decode_errors = ""
                processing_errors = unexpected_pdus = ""
                for (j = i + 1; j <= NF; j++) {
                    token = $j
                    separator = index(token, "=")
                    if (!separator) {
                        continue
                    }
                    key = substr(token, 1, separator - 1)
                    value = substr(token, separator + 1)
                    if (key == "status") status = value
                    else if (key == "node") node = value
                    else if (key == "indications") indications = value
                    else if (key == "decoded") decoded = value
                    else if (key == "records") records = value
                    else if (key == "values") values = value
                    else if (key == "influx_ok") influx_ok = value
                    else if (key == "influx_failed") influx_failed = value
                    else if (key == "empty") empty = value
                    else if (key == "decode_errors") decode_errors = value
                    else if (key == "processing_errors") processing_errors = value
                    else if (key == "unexpected_pdus") unexpected_pdus = value
                }

                if (substr(node, 1, 2) == "b\047") {
                    node = substr(node, 3)
                    if (substr(node, length(node), 1) == "\047") {
                        node = substr(node, 1, length(node) - 1)
                    }
                }
                if (node != "") {
                    print node, status, indications, decoded, records, values, influx_ok, \
                        influx_failed, empty, decode_errors, processing_errors, unexpected_pdus
                }
            }
        }
    '
}

xapp_gate() {
    require_kubectl || { echo "$V_UNKNOWN"; return; }

    if ! ns_exists "$NS_RICXAPP"; then
        log_err "namespace '$NS_RICXAPP' does not exist — the xApp is not deployed"
        echo "$V_UNKNOWN"
        return
    fi

    # Pods are named ricxapp-<xapp>-<hash>-<hash> and are managed by the RIC's
    # dms_cli, not by a plain Deployment — so match by substring.
    if ! pod_is_running "$NS_RICXAPP" "$XAPP_DEPLOY"; then
        log_err "no Running pod matching '$XAPP_DEPLOY' in $NS_RICXAPP"
        kubectl -n "$NS_RICXAPP" get pods -o wide >&2 2>/dev/null
        echo "$V_GATE_DEPS"
        return
    fi
    log "xApp pod: Running"

    # A transient failed attempt is expected while the xApp retries. Gate only
    # when one configured subscription target repeatedly fails in the window.
    local pod output failures repeated health_output health_records prefix state
    pod=$(find_pod "$NS_RICXAPP" "$XAPP_DEPLOY")
    if [ -z "$pod" ]; then
        log_err "cannot find xApp pod to read subscription failure logs"
        echo "$V_UNKNOWN"
        return
    fi

    # A zombie xApp (container Running, process dead since framework init)
    # produces no subscription failures and no XAPP_HEALTH lines, so without
    # this it would surface much later as a generic health failure. Name the
    # cause and hand the workflow something it can act on.
    local init_failure
    if init_failure=$(xapp_init_failure "$NS_RICXAPP" "$pod") && [ -n "$init_failure" ]; then
        log_err "the xApp process died during framework init — the container only looks"
        log_err "  alive because the RMR thread keeps logging:"
        printf '%s\n' "$init_failure" | sed 's/^/    /' >&2
        log_err "  restart the xApp to get a fresh process; if it recurs the host is out of"
        log_err "  fs.inotify.max_user_instances (check the node carrying the RIC)"
        echo "gate:xapp-health"
        return
    fi
    if ! output=$(kubectl -n "$NS_RICXAPP" logs "$pod" --since="$XAPP_SUB_FAILURE_WINDOW" 2>/dev/null); then
        log_err "cannot read recent xApp logs from $pod"
        echo "$V_UNKNOWN"
        return
    fi
    failures=$(printf '%s\n' "$output" \
        | grep -oE 'XAPP_SUBSCRIPTION_FAILURE target=[^[:space:]]+ attempt=[^[:space:]]+' \
        | sed -E 's/.*target=([^[:space:]]+) attempt=([^[:space:]]+).*/\1 \2/' \
        | sort \
        | uniq \
        | awk '{ failures[$1]++ } END { for (target in failures) printf "%s=%s\n", target, failures[target] }')
    repeated=$(printf '%s\n' "$failures" \
        | awk -F= -v threshold="$XAPP_SUB_FAILURE_THRESHOLD" '$2 >= threshold { printf "%s=%s ", $1, $2 }')
    if [ -n "$repeated" ]; then
        log_err "xApp subscription targets repeatedly failed in the last ${XAPP_SUB_FAILURE_WINDOW}: ${repeated}"
        echo "gate:xapp-sub"
        return
    fi

    if [ -n "$failures" ]; then
        log "xApp has subscription failure(s), but none reached the retry threshold"
        if [ "$PROBE" = "1" ]; then
            printf '%s\n' "$failures" >&2
        fi
    else
        log "no xApp subscription failures in the last ${XAPP_SUB_FAILURE_WINDOW}"
    fi

    # --- is the xApp old enough to be judged on a health record? -------------
    #
    # Deliberately AFTER the init-failure and subscription checks: those are
    # immediate evidence and must not be masked by a young pod. Everything below
    # reads the health summaries, which an xApp can only have produced after at
    # least one 60 s flush.
    local started
    # The pod, not the container: remediate.sh restarts the Deployment, which
    # rolls a new pod, so the pod's startTime is the clock that was reset.
    started=$(kubectl -n "$NS_RICXAPP" get pod "$pod" \
        -o jsonpath='{.status.startTime}' 2>/dev/null)
    if xapp_too_young "$started" "$XAPP_HEALTH_MIN_AGE"; then
        log_warn "xApp ${pod} started at ${started}, younger than ${XAPP_HEALTH_MIN_AGE}:"
        log_warn "  it cannot have flushed a health record yet, so its health is not judged"
        log_warn "  from an empty window. The pod and subscription checks above already passed."
        echo "$V_SKIPPED"
        return
    fi
    probe "xApp ${pod} started at ${started} (>= ${XAPP_HEALTH_MIN_AGE}): judging its health"

    if ! health_output=$(kubectl -n "$NS_RICXAPP" logs "$pod" --since="$XAPP_HEALTH_WINDOW" 2>/dev/null); then
        log_err "cannot read recent xApp health summaries from $pod"
        echo "unknown"
        return
    fi
    health_records=$(printf '%s\n' "$health_output" | xapp_health_records)

    # Client-side evidence that the WRITE TARGET is the broken party, not the
    # xApp. A storage-engine stall surfaces here as a requests/urllib3 timeout
    # (it is not an InfluxDBError, so write_to_influxdb lets it escape and the
    # handler counts it as processing_errors). Keep this narrow: only the write
    # path, never a decode/ASN.1 error — those really are the xApp's fault.
    #
    # Read over the SHORT window (3m), not the 10m health window: the errors
    # stop as soon as the DB recovers, and a stale 10m window would keep
    # returning `gate:xapp-influx` for a system that is already healthy.
    local influx_output influx_errors
    if ! influx_output=$(kubectl -n "$NS_RICXAPP" logs "$pod" --since="$XAPP_INFLUX_ERROR_WINDOW" 2>/dev/null); then
        log_warn "cannot read the xApp log over ${XAPP_INFLUX_ERROR_WINDOW} — cannot attribute a write failure"
        influx_output=""
    fi
    influx_errors=$(printf '%s\n' "$influx_output" \
        | grep -cE 'Unexpected error parsing or writing KPM metrics.*(Read timed out|timed out|HTTPConnectionPool|Connection refused|Connection reset|Max retries exceeded|database: timeout)' \
        || true)
    influx_errors=${influx_errors:-0}
    if [ "$influx_errors" -gt 0 ]; then
        log_warn "${influx_errors} InfluxDB write error(s) in the last ${XAPP_INFLUX_ERROR_WINDOW}"
    fi

    for prefix in $GNB_E2_EXPECTED_NODE_PREFIXES; do
        # Classify WHY the prefix is unhealthy:
        #   influx      the indication path progressed (received -> decoded ->
        #               records -> values) but the write did not land. That is
        #               a dependency failure; restarting the xApp cannot fix it.
        #   unhealthy   the indication path itself did not progress.
        state=$(printf '%s\n' "$health_records" | awk \
            -v prefix="$prefix" \
            -v wfail="$influx_errors" \
            -v wthr="$XAPP_INFLUX_ERROR_THRESHOLD" '
            index($1, prefix) == 1 {
                found = 1
                if ($2 == "OK" && $3 + 0 > 0 && $4 + 0 > 0 &&
                    $5 + 0 > 0 && $6 + 0 > 0 && $7 + 0 > 0 &&
                    $8 + 0 == 0 && $9 + 0 == 0 && $10 + 0 == 0 &&
                    $11 + 0 == 0 && $12 + 0 == 0) {
                    healthy = 1
                }
                # The indication path itself works: indications were received,
                # decoded, and metric records/values were extracted.
                #
                # `influx_failed > 0` is direct evidence (the xApp counted a
                # failed write). `influx_ok == 0` alone can be a race with the
                # 60 s summary flush, so it needs the log to corroborate it.
                if ($3 + 0 > 0 && $4 + 0 > 0 && $5 + 0 > 0 && $6 + 0 > 0) {
                    progressed = 1
                    if ($8 + 0 > 0) {
                        influx = 1
                    }
                    if ($7 + 0 == 0 && wfail + 0 >= wthr) {
                        influx = 1
                    }
                    if ($11 + 0 > 0 && wfail + 0 >= wthr) {
                        influx = 1
                    }
                }
            }
            END {
                if (!found) print "missing"
                else if (healthy) print "healthy"
                else if (influx) print "influx"
                else print "unhealthy"
            }
        ')
        if [ "$state" = "influx" ]; then
            log_err "xApp is receiving indications for '$prefix' but its InfluxDB writes are not landing (window=$XAPP_HEALTH_WINDOW)"
            log_err "  this is a dependency verdict — InfluxDB owns the write path; do not restart the xApp"
            if [ "$PROBE" = "1" ]; then
                printf '%s\n' "$health_records" | awk -v prefix="$prefix" 'index($1, prefix) == 1' >&2
            fi
            echo "$V_GATE_XAPP_INFLUX"
            return
        fi
        if [ "$state" != "healthy" ]; then
            log_err "xApp has no recent successful indication/metric writes for E2 function prefix '$prefix' (state=$state, window=$XAPP_HEALTH_WINDOW)"
            if [ "$PROBE" = "1" ]; then
                printf '%s\n' "$health_records" | awk -v prefix="$prefix" 'index($1, prefix) == 1' >&2
            fi
            echo "gate:xapp-health"
            return
        fi
        log "xApp indication and metric writes are healthy for E2 function prefix '$prefix'"
    done

    if [ "$PROBE" = "1" ]; then
        printf '%s\n' "$output" | grep 'XAPP_SUBSCRIPTION_FAILURE' >&2 || true
        printf '%s\n' "$health_records" >&2
    fi
    echo "$V_HEALTHY"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    xapp_gate | { read -r v; verdict "$v"; }
fi
