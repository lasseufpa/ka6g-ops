#!/usr/bin/env bash
# Gate: is the KPM xApp receiving, processing, and persisting E2 indications?
#
# The last hop of the chain. A healthy RIC + gNB with an xApp that never
# subscribed looks identical at every other layer: all pods Ready, no metrics
# in InfluxDB. This gate is the only place that shows it.
#
# Verdict: healthy | gate:deps | gate:xapp-sub | gate:xapp-health | unknown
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

    if ! health_output=$(kubectl -n "$NS_RICXAPP" logs "$pod" --since="$XAPP_HEALTH_WINDOW" 2>/dev/null); then
        log_err "cannot read recent xApp health summaries from $pod"
        echo "unknown"
        return
    fi
    health_records=$(printf '%s\n' "$health_output" | xapp_health_records)

    for prefix in $GNB_E2_EXPECTED_NODE_PREFIXES; do
        state=$(printf '%s\n' "$health_records" | awk -v prefix="$prefix" '
            index($1, prefix) == 1 {
                found = 1
                if ($2 == "OK" && $3 + 0 > 0 && $4 + 0 > 0 &&
                    $5 + 0 > 0 && $6 + 0 > 0 && $7 + 0 > 0 &&
                    $8 + 0 == 0 && $9 + 0 == 0 && $10 + 0 == 0 &&
                    $11 + 0 == 0 && $12 + 0 == 0) {
                    healthy = 1
                }
            }
            END {
                if (!found) print "missing"
                else if (healthy) print "healthy"
                else print "unhealthy"
            }
        ')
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
