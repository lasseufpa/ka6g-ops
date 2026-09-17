#!/usr/bin/env bash
# Shared helpers for the ka6g-testbed ops scripts.
#
# OUTPUT CONTRACT — do not break it, the Argo templates depend on it:
#   stdout     exactly one verdict token, and nothing else
#   stderr     all human-readable detail
#   exit 0     healthy | 1 gate failed | 2 could not determine
#
# Every helper logs to stderr, so `verdict()` may be the only stdout write in
# a script. Argo captures stdout into /out/verdict and stderr into /out/detail.

# Deliberately no "already loaded" guard: sourcing this file twice must be safe
# AND must pick up edits. Every tunable below uses the idempotent
# ${VAR:-default} form, so re-sourcing never clobbers an exported override, and
# the ordering-vs-arrays example earlier showed how a single `local` statement
# can expand a variable before it is set under `set -u`.

set -uo pipefail

# ---------------------------------------------------------------------------
# Targets and namespaces (override from the environment / the Workflow spec)
# ---------------------------------------------------------------------------
NS_TP="${NS_TP:-tp-net}"                   # transport network, 5G core, RAN
NS_RICPLT="${NS_RICPLT:-ricplt}"           # near-RT RIC platform
NS_RICXAPP="${NS_RICXAPP:-ricxapp}"        # RIC xApps

GNB_DEPLOY="${GNB_DEPLOY:-ocudu-gnb}"      # tp-net
CORE_AMF="${CORE_AMF:-open5gs-amf}"        # tp-net
CORE_UPF="${CORE_UPF:-open5gs-upf}"        # tp-net
XAPP_NAME="${XAPP_NAME:-hw-python}"        # ricxapp, pods are ricxapp-<name>-*
XAPP_DEPLOY="${XAPP_DEPLOY:-ricxapp-${XAPP_NAME}}"

# ---------------------------------------------------------------------------
# Tunables — VERIFY THESE AGAINST YOUR INSTALL (see README "Limitations" #1)
#
# The RIC/xApp tunables below were verified against the live testbed. The GNB_*
# ones were NOT: they were written while the O1-adapter adaptation was still in
# progress. Treat the GNB_* patterns as provisional and re-derive them from the
# logs of a known-good gNB before letting them drive automation. (The Argo
# Workflow keeps the gNB steps disabled by default for this reason.)
# ---------------------------------------------------------------------------
HTTP_TIMEOUT="${HTTP_TIMEOUT:-6}"          # seconds, per request
PROBE="${PROBE:-0}"                        # 1 = dump raw API/log payloads
LOG_TAIL="${LOG_TAIL:-4000}"               # log lines to scan per pod

# e2mgr REST API. Port 3800 is confirmed from the chart
# (ric-dep/.../nearrt-ric-common/templates/_e2mgr.tpl -> 3800).
E2MGR_API_PATH="${E2MGR_API_PATH:-/v1/nodeb/states}"
SUBMGR_API_PATH="${SUBMGR_API_PATH:-/ric/v1/subscriptions}"
E2MGR_PORT="${E2MGR_PORT:-3800}"
SUBMGR_PORT="${SUBMGR_PORT:-8080}"

# gNB log vocabulary. Pattern for OCUDU is taken from
# ran-helm-charts/ocudu-gnb/README.md ("N2: Connection to AMF ... completed").
# The E2 pattern is a GUESS and must be confirmed against your image.
GNB_N2_OK_REGEX="${GNB_N2_OK_REGEX:-N2: Connection to AMF .*(completed|established)}"
GNB_E2_OK_REGEX="${GNB_E2_OK_REGEX:-(E2|SCTP).*(Setup Response|setup.*accepted|Connection.*established|connected)}"
GNB_FAIL_REGEX="${GNB_FAIL_REGEX:-(Failed to connect to AMF|timed out|E2.*(rejected|failed)|CU-CP.*crash)}"

# Startup / configuration failures.
#
# These get their own gate because a restart cannot fix them: the process will
# fail the same way. Restarting on this evidence would be a flap loop that
# never converges, so gate:gnb-crash is deliberately NOT auto-remediated.
GNB_CRASH_REGEX="${GNB_CRASH_REGEX:-(was not expected|Run with --help|terminate called|Segmentation fault|\[FATAL\]|Config file not found|unknown option)}"

# A container that keeps restarting is not fixed by restarting it again. Once
# the restart count reaches this, the gate treats it as a startup failure rather
# than a transient one.
GNB_RESTART_THRESHOLD="${GNB_RESTART_THRESHOLD:-3}"

# Container names in the OCUDU pod. The gNB and the O1 adapter are separated by
# name because they fail for completely different reasons, and during O1
# adaptation work the adapter crash-looping is an expected state rather than a
# runtime fault — reporting it as "the gNB is broken" would be misleading.
GNB_CONTAINER_NAME="${GNB_CONTAINER_NAME:-ocudu-gnb}"
O1_CONTAINER_NAME="${O1_CONTAINER_NAME:-ocudu-o1-adapter}"

# xApp log vocabulary — also a guess, confirm it.
XAPP_SUB_OK_REGEX="${XAPP_SUB_OK_REGEX:-(subscription|Subscribe).*(success|created|accepted|acknowledged)}"
XAPP_SUB_FAIL_REGEX="${XAPP_SUB_FAIL_REGEX:-(subscription|Subscribe).*(fail|error|reject|timeout)}"

# SDL key namespaces — VERIFIED on the live testbed (see README):
#   {e2Manager},RAN:<inventoryName>   one key per E2 node the RIC has registered
#   {submgr_e2SubsDb},<id>            one key per E2 subscription
# These are the authoritative signals: the xApp reads node state from the SDL,
# so if it is not there the xApp will never subscribe, no matter what e2mgr's
# REST API says. Redis globs support * ? [..]; braces are literal.
SDL_NODE_PATTERN="${SDL_NODE_PATTERN:-{e2Manager},RAN:*}"
SDL_SUBS_PATTERN="${SDL_SUBS_PATTERN:-{submgr_e2SubsDb},*}"

# ---------------------------------------------------------------------------
# Verdict tokens
#
# These are consumed by the scripts that source this file rather than used
# here, so the linter flags them as unused. Hence the disable directives.
# ---------------------------------------------------------------------------
# shellcheck disable=SC2034
V_HEALTHY="healthy"
# shellcheck disable=SC2034
V_GATE_DEPS="gate:deps"
# shellcheck disable=SC2034
V_UNKNOWN="unknown"

# Not a failure and not a pass: the check was not applicable. The Argo
# assert-healthy step treats it as non-failing but prints it, so "we did not
# check" is never silently indistinguishable from "it is fine".
# shellcheck disable=SC2034
V_SKIPPED="skipped"

# ---------------------------------------------------------------------------
# Logging (always stderr)
# ---------------------------------------------------------------------------
_ts() { date +'%Y-%m-%d %H:%M:%S'; }

log()     { echo "[$(_ts)] [INFO]  $*" >&2; }
log_warn() { echo "[$(_ts)] [WARN]  $*" >&2; }
log_err()  { echo "[$(_ts)] [ERROR] $*" >&2; }

# Print a command's output as probe detail when PROBE=1
probe() {
    [ "$PROBE" = "1" ] || return 0
    echo "[$(_ts)] [PROBE] $*" >&2
}

# Emit the single stdout verdict and exit accordingly.
#   verdict healthy        -> exit 0
#   verdict <gate token>   -> exit 1
#   verdict unknown        -> exit 2
verdict() {
    local v="${1:?verdict requires a token}"
    echo "$v"
    case "$v" in
        "$V_HEALTHY"|"$V_SKIPPED") return 0 ;;
        "$V_UNKNOWN")          return 2 ;;
        *)                     return 1 ;;
    esac
}

have() { command -v "$1" >/dev/null 2>&1; }

require_kubectl() {
    if ! have kubectl; then
        log_err "kubectl not found in PATH"
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Kubernetes helpers
# ---------------------------------------------------------------------------
ns_exists() {
    kubectl get namespace "$1" >/dev/null 2>&1
}

# deploy_exists <ns> <name>
deploy_exists() {
    kubectl -n "$1" get deploy "$2" >/dev/null 2>&1
}

# wait_rollout <ns> <kind/name> <timeout> — used by remediate.sh
wait_rollout() {
    kubectl -n "$1" rollout status "$2" --timeout="$3" >&2
}

# find_deploy <ns> <substr> — first Deployment whose name contains <substr>.
# RIC deployment names are release-name dependent (r3-e2mgr vs ricplt-e2mgr),
# so never hardcode them.
find_deploy() {
    local ns="$1" sub="$2"
    kubectl -n "$ns" get deploy -o jsonpath='{.items[*].metadata.name}' 2>/dev/null \
        | tr ' ' '\n' | grep -F -- "$sub" | head -n1
}

# find_statefulset <ns> <substr>
find_statefulset() {
    local ns="$1" sub="$2"
    kubectl -n "$ns" get sts -o jsonpath='{.items[*].metadata.name}' 2>/dev/null \
        | tr ' ' '\n' | grep -F -- "$sub" | head -n1
}

# find_pod <ns> <substr> — first pod whose name contains <substr>
find_pod() {
    local ns="$1" sub="$2"
    kubectl -n "$ns" get pods -o jsonpath='{.items[*].metadata.name}' 2>/dev/null \
        | tr ' ' '\n' | grep -F -- "$sub" | head -n1
}

# pod_is_running <ns> <substr> — true when at least one matching pod is Running
pod_is_running() {
    local ns="$1" sub="$2" phase
    phase=$(kubectl -n "$ns" get pods -o jsonpath="{range .items[*]}{.metadata.name}{'='}{.status.phase}{'\n'}{end}" 2>/dev/null \
        | grep -F -- "$sub" | grep -c '=Running')
    [ "${phase:-0}" -gt 0 ]
}

# deploy_ready <ns> <name> — available replicas > 0
deploy_ready() {
    local ns="$1" name="$2" n
    n=$(kubectl -n "$ns" get deploy "$name" -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
    [ -n "$n" ] && [ "$n" -gt 0 ]
}

# ---------------------------------------------------------------------------
# HTTP access to in-cluster services
#
# In an Argo step pod the direct URL works (same cluster). From a laptop it
# does not, so we fall back to exec'ing curl/wget inside a pod of that
# namespace. Override E2MGR_URL / SUBMGR_URL to point at a port-forward.
# ---------------------------------------------------------------------------
http_get() {
    local url="$1" ns="$2" pod_sub="$3" out

    if have curl; then
        out=$(curl -sf --max-time "$HTTP_TIMEOUT" "$url" 2>/dev/null) && { printf '%s' "$out"; return 0; }
    fi

    # Fallback: run the request from inside a pod in the target namespace.
    local pod
    pod=$(find_pod "$ns" "$pod_sub")
    if [ -n "$pod" ]; then
        out=$(kubectl -n "$ns" exec "$pod" -- sh -c \
            "curl -sf --max-time $HTTP_TIMEOUT '$url' 2>/dev/null || wget -q -O - --timeout=$HTTP_TIMEOUT '$url' 2>/dev/null" \
            2>/dev/null)
        if [ -n "$out" ]; then
            printf '%s' "$out"
            return 0
        fi
    fi

    log_err "cannot reach $url (tried direct curl and kubectl exec into $ns/$pod_sub)"
    log_err "  - inside the cluster (Argo step) this should just work"
    log_err "  - from a laptop: set E2MGR_URL/SUBMGR_URL to a port-forward, e.g."
    log_err "      kubectl -n $ns port-forward svc/<name> $E2MGR_PORT:$E2MGR_PORT &"
    return 1
}

# Discover an in-cluster URL for a service by name substring and port.
# Sets nothing; prints the URL.
#
# Prefers a Service whose name also contains "http": the RIC platform exposes
# both an -http and an -rmr Service for the same component (e.g.
# service-ricplt-e2mgr-http and service-ricplt-e2mgr-rmr), and a naive
# substring match can pick the wrong one.
svc_url() {
    local ns="$1" sub="$2" port="$3" names svc
    names=$(kubectl -n "$ns" get svc -o jsonpath='{.items[*].metadata.name}' 2>/dev/null | tr ' ' '\n')
    svc=$(printf '%s\n' "$names" | grep -F -- "$sub" | grep -F -- 'http' | head -n1)
    [ -n "$svc" ] || svc=$(printf '%s\n' "$names" | grep -F -- "$sub" | head -n1)
    [ -n "$svc" ] || return 1
    printf 'http://%s.%s.svc.cluster.local:%s' "$svc" "$ns" "$port"
}

# ---------------------------------------------------------------------------
# Reaching an HTTP API *inside* a pod.
#
# Why this exists and is preferred over the Service URL: on this testbed the
# RIC platform's REST APIs bind to the pod's own address, and cross-pod
# traffic to the Service ClusterIP was observed to be refused even though the
# Endpoints were populated. Exec'ing into a pod of the same namespace and
# calling http://localhost:<port> was the only mechanism verified to work.
#
# The alternative (a Service URL) is tried second, and the caller's own
# network third, because an Argo step pod may or may not be able to reach
# ClusterIPs depending on CNI policy.
#
#   http_local_get <ns> <pod-substring> <port> <path>
# ---------------------------------------------------------------------------
http_local_get() {
    local ns="$1" pod_sub="$2" port="$3" path="$4" pod out
    pod=$(find_pod "$ns" "$pod_sub")
    [ -n "$pod" ] || { log_err "http_local_get: no pod matching '$pod_sub' in $ns"; return 1; }
    out=$(kubectl -n "$ns" exec "$pod" -- \
        curl -sf --max-time "$HTTP_TIMEOUT" "http://localhost:${port}${path}" 2>/dev/null)
    if [ -n "$out" ]; then
        printf '%s' "$out"
        return 0
    fi
    log_err "http_local_get: no answer from localhost:${port}${path} inside $ns/$pod"
    return 1
}

# ---------------------------------------------------------------------------
# Container state signals.
#
# Why these exist: a crash-looping container's log tail is an UNSTABLE signal.
# Depending on when you look, the window may or may not still contain the
# original error, so a log-only crash check flickers between "crash" and "no
# crash". That flicker is dangerous here: the non-crash branch leads to
# gate:gnb-n2, whose remediation is "restart the gNB" — pointless, and a flap
# loop, when the process dies on startup every time.
#
# The container's own state is stable and cheap to read.
#
# NOTE: do NOT hardcode containerStatuses[0]. The OCUDU pod has three
# containers (ocudu-gnb, ocudu-o1-adapter, netconf-server) and it is entirely
# possible for the gNB container to be healthy while a sidecar crash-loops —
# observed on this testbed, where the O1 adapter had 4 restarts while the gNB
# had 0. Reporting every container is also diagnostic: with
# ENABLE_OCUDU_O1=true the O1 adapter supplies the config, so its failure
# explains gNB configuration problems.
#
#   pod_container_signals <ns> <pod-substring>
#     -> one line per container:
#        "<name> ready=<t|f> restarts=<n> waiting=<reason> last=<reason>"
# ---------------------------------------------------------------------------
pod_container_signals() {
    local ns="$1" sub="$2" pod
    pod=$(find_pod "$ns" "$sub")
    [ -n "$pod" ] || return 0
    kubectl -n "$ns" get pod "$pod" -o jsonpath=\
'{range .status.containerStatuses[*]}{.name}{" ready="}{.ready}{" restarts="}{.restartCount}{" waiting="}{.state.waiting.reason}{" last="}{.lastState.terminated.reason}{"\n"}{end}' 2>/dev/null
}

# max_restarts_in <signals> — the highest restart count across containers
max_restarts_in() {
    printf '%s' "$1" | sed -n 's/.*restarts=\([0-9]*\).*/\1/p' | sort -n | tail -n1
}

# failing_container <signals> — name of the first container that is failing to
# start (fatal waiting reason, or restarts over the threshold), else empty.
failing_container() {
    local lines="$1" name restarts

    name=$(printf '%s' "$lines" \
        | grep -E 'waiting=(CrashLoopBackOff|RunContainerError|CreateContainerConfigError|ImagePullBackOff|ErrImagePull)' \
        | head -n1 | cut -d' ' -f1)
    [ -n "$name" ] && { printf '%s' "$name"; return 0; }

    while IFS= read -r line; do
        [ -n "$line" ] || continue
        case "$line" in *last=OOMKilled*) printf '%s' "${line%% *}"; return 0 ;; esac
        restarts=$(printf '%s' "$line" | sed -n 's/.*restarts=\([0-9]*\).*/\1/p')
        if [ "${restarts:-0}" -ge "$GNB_RESTART_THRESHOLD" ]; then
            printf '%s' "${line%% *}"
            return 0
        fi
    done <<< "$lines"

    return 0
}

# redis_cli <args...> — run redis-cli inside the dbaas pod (the SDL).
# Prints stdout; returns non-zero if the pod is missing or the command failed.
redis_cli() {
    local pod
    pod=$(find_pod "$NS_RICPLT" "dbaas")
    [ -n "$pod" ] || { log_err "redis_cli: no dbaas pod in $NS_RICPLT"; return 1; }
    kubectl -n "$NS_RICPLT" exec "$pod" -- redis-cli "$@" 2>/dev/null
}

# sdl_count <glob-pattern> — number of SDL keys matching the pattern.
sdl_count() {
    local pattern="$1" n
    n=$(redis_cli --scan --pattern "$pattern" | grep -c . )
    probe "SDL '${pattern}' -> ${n} key(s)"
    printf '%s' "${n:-0}"
}

# ---------------------------------------------------------------------------
# Transport network (Mininet + ONOS)
#
# Verified topology, 2026-09-17:
#   gNB pod   n2 10.0.2.92/24  n3 10.0.3.92/24   (mininet mode)
#             routes 172.21.0.0/16, 172.21.4.0/22 via 10.0.2.254
#   Mininet   n2-gnb 10.0.2.254/24, n3-gnb 10.0.3.254/24  (RAN-side gateways)
#             n2-amf 172.21.6.200/22, n3-upf 172.21.8.200/22 (core-side gateways)
#   Core      AMF n2 172.21.6.94/22, UPF n3 172.21.8.95/22
#             AMF routes 10.0.2.0/24 via 172.21.6.200
#   ONOS      onos-service.<ns>:8181, creds onos/rocks, OF on 6653
#   direct    instead uses gNB 172.21.6.96/22 + 172.21.8.96/22 and no routes
#
# Why the vantage point matters: the RAN-side and core-side gateways live ON the
# Mininet pod, so a ping between the Mininet pod and either endpoint is a
# same-subnet check that never enters the emulated fabric. Only gNB <-> core pod
# traffic exercises it. The injected latency (~96 ms on n2, ~16 ms on n3 in the
# live capture) is itself evidence the packets crossed Mininet.
# ---------------------------------------------------------------------------
NAD_GNB_N2="${NAD_GNB_N2:-ocudu-gnb-n2}"
NAD_GNB_N3="${NAD_GNB_N3:-ocudu-gnb-n3}"
NAD_AMF_N2="${NAD_AMF_N2:-open5gs-amf-n2}"
NAD_UPF_N3="${NAD_UPF_N3:-open5gs-upf-n3}"

MININET_DEPLOY="${MININET_DEPLOY:-mininet}"
ONOS_DEPLOY="${ONOS_DEPLOY:-onos-onos}"

ONOS_URL="${ONOS_URL:-http://onos-service.${NS_TP}.svc.cluster.local:8181}"
ONOS_USER="${ONOS_USER:-onos}"
ONOS_PASSWORD="${ONOS_PASSWORD:-rocks}"

# nad_config <name> — raw CNI config of a NetworkAttachmentDefinition.
nad_config() {
    kubectl -n "$NS_TP" get net-attach-def "$1" -o jsonpath='{.spec.config}' 2>/dev/null
}

# first_addr_from_nad <name> — the first address in the NAD's ipam.addresses.
#
# The stored spec.config keeps the original formatting, i.e. pretty-printed
# across several lines with a space after the colon, so it is minified FIRST.
# Without that, the pattern silently matches nothing and every endpoint resolves
# to the empty string.
#
# Parsed from the addresses array specifically, because the same blob also
# contains route destinations and gateways that would otherwise match first.
first_addr_from_nad() {
    nad_config "$1" \
        | tr -d ' \t\n' \
        | grep -oE '"addresses":\[[^]]*\]' \
        | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' \
        | head -n1
}

# mininet_mode <nad-name> — prints "mininet", "direct" or "" (unknown).
# Decided from the NAD, which is declarative and does not depend on any pod
# being executable: only the mininet address plan uses 10.0.2.x / 10.0.3.x.
mininet_mode() {
    local cfg
    cfg=$(nad_config "$1")
    [ -n "$cfg" ] || return 0
    case "$cfg" in
        *10.0.2.*|*10.0.3.*) printf 'mininet' ;;
        *172.21.*)           printf 'direct'  ;;
    esac
}

# pod_ping <ns> <pod-or-deploy> <container|-> <target>
#   prints "ok <rtt_ms>" | "fail" | "notest".
#
# "notest" is the important one: the OCUDU pod's containers are unstable during
# the O1 work, so exec can fail outright. That is a broken measurement, not a
# broken network, and it must never be reported as packet loss.
pod_ping() {
    # Declared one per statement on purpose: inside a single `local` statement
    # the arguments array is expanded before the earlier assignments are visible
    # under `set -u`, which produced an unbound-variable crash that was then
    # silently misread as a passing test.
    local ns="$1"
    local sel="$2"
    local container="$3"
    local target="$4"
    local out pod
    local args

    # Resolve the selector to a REAL POD NAME first.
    #
    # `kubectl exec <name>` treats <name> as a pod, so passing a Deployment name
    # such as "open5gs-amf" yields `Error from server (NotFound): pods
    # "open5gs-amf" not found` with rc=1 — which was then scored as packet loss
    # and reported a perfectly healthy path as broken. Any "deploy/" prefix is
    # stripped so callers can pass either form.
    pod=$(find_pod "$ns" "${sel#*/}")
    if [ -z "$pod" ]; then
        printf 'notest'
        return 0
    fi

    args=(-n "$ns" exec "$pod")
    [ -n "$container" ] && [ "$container" != "-" ] && args+=(-c "$container")
    args+=(-- ping -c 2 -W 3 "$target")

    out=$(kubectl "${args[@]}" 2>&1)
    case "$out" in
        # Any of these mean "no measurement was taken", never "packets were
        # lost". "not found" covers both the wrong-selector case above and a
        # missing ping/ip binary in the container.
        *"not found"*|*"OCI runtime"*|*"failed to exec"*|*"cannot exec"*|*"unable to upgrade connection"*)
            printf 'notest'; return 0 ;;
    esac
    case "$out" in
        *"packet loss"*)
            if printf '%s' "$out" | grep -qE '[^0-9]0% packet loss'; then
                printf 'ok %s' "$(printf '%s' "$out" | sed -n 's/.*rtt min\/avg\/max\/mdev = \([0-9.]*\)\/.*/\1/p')"
            else
                printf 'fail'
            fi
            ;;
        *)
            # No ping statistics and no recognised error: refuse to claim either
            # outcome rather than guess.
            printf 'notest'
            ;;
    esac
}

# onos_get <path> — GET the ONOS REST API.
#
# Executed from inside a tp-net pod rather than from the caller: the RIC REST
# APIs were observed to be unreachable via Service ClusterIPs on this cluster,
# and the core pods are the stable, curl-equipped vantage point in tp-net.
onos_get() {
    local path="$1" out
    out=$(kubectl -n "$NS_TP" exec "deploy/$CORE_AMF" -- \
        curl -s -u "${ONOS_USER}:${ONOS_PASSWORD}" --max-time 8 "${ONOS_URL}${path}" 2>/dev/null)
    [ -n "$out" ] || return 1
    printf '%s' "$out"
}

# onos_devices_available — number of switches ONOS reports as available.
onos_devices_available() {
    local body
    body=$(onos_get /onos/v1/devices) || { printf ''; return 0; }
    probe "ONOS devices -> ${body:0:300}"
    printf '%s' "$body" | grep -o '"available":true' | grep -c .
}

# onos_links_summary — prints "<not-active>/<total>" for DIRECT links.
# Counts are reported rather than reduced to a boolean so that "found no links
# at all" cannot be mistaken for "every link is fine".
onos_links_summary() {
    local body total active
    body=$(onos_get /onos/v1/links) || { printf '0/0'; return 0; }
    probe "ONOS links -> ${body:0:300}"
    total=$(printf '%s' "$body" | grep -o '"type":"DIRECT"' | grep -c .)
    active=$(printf '%s' "$body" | grep -o '"state":"ACTIVE"' | grep -c .)
    printf '%s/%s' "$(( ${total:-0} - ${active:-0} ))" "${total:-0}"
}

# ---------------------------------------------------------------------------
# Log scanning
#
# "Most recent event wins": a log that said OK once and then failed repeatedly
# is NOT healthy. We compare the line number of the last OK match with the line
# number of the last failure match.
#
#   log_verdict <namespace> <pod-substring> <ok-regex> <fail-regex>
# prints: ok | fail | absent
# ---------------------------------------------------------------------------
log_lines() {
    local ns="$1" sub="$2" pod
    # Resolve the pod by name substring FIRST.
    #
    # A label selector looked attractive but is wrong in practice: the xApp pods
    # carry `app=ricxapp-hw-python` while the RAN pods carry different labels,
    # and `kubectl logs -l <non-matching>` exits 0 with no output — so the
    # fallback never ran and the gate saw an empty log instead of falling
    # through. Substring matching on the pod name works for all of them.
    pod=$(find_pod "$ns" "$sub")
    [ -n "$pod" ] || return 0
    kubectl -n "$ns" logs "$pod" --tail="$LOG_TAIL" 2>/dev/null
}

log_verdict() {
    local ns="$1" pod_sub="$2" ok_re="$3" fail_re="$4"
    local lines last_ok last_fail

    lines=$(log_lines "$ns" "$pod_sub")
    if [ -z "$lines" ]; then
        echo "absent"
        return
    fi

    last_ok=$(printf '%s\n' "$lines" | grep -nEi -- "$ok_re" | tail -n1 | cut -d: -f1)
    last_fail=$(printf '%s\n' "$lines" | grep -nEi -- "$fail_re" | tail -n1 | cut -d: -f1)

    probe "pod=$pod_sub last_ok_line=${last_ok:-none} last_fail_line=${last_fail:-none}"

    if [ -z "$last_ok" ]; then
        echo "fail"
    elif [ -n "$last_fail" ] && [ "$last_fail" -gt "$last_ok" ]; then
        echo "fail"
    else
        echo "ok"
    fi
}

# log_grep <namespace> <pod-substring> <regex> — print matching lines to stderr
log_grep() {
    local ns="$1" pod_sub="$2" re="$3"
    log_lines "$ns" "$pod_sub" | grep -nEi -- "$re" | tail -n20 >&2
}

# ---------------------------------------------------------------------------
# Shared predicate.
#
# It lives here, not in verify-gnb.sh, to keep the dependency direction
# one-way: verify-gnb.sh -> verify-ric.sh -> lib.sh. verify-ric.sh needs to
# know whether the gNB is CLAIMING E2 (to decide if an empty node registry is a
# fault or just an unattached gNB), and verify-gnb.sh needs the RIC's internal
# health (to avoid blaming the gNB when the RIC is the broken party). Putting
# this in lib.sh breaks what would otherwise be a cycle.
# ---------------------------------------------------------------------------
gnb_claims_e2() {
    [ "$(log_verdict "$NS_TP" "$GNB_DEPLOY" "$GNB_E2_OK_REGEX" "$GNB_FAIL_REGEX")" = "ok" ]
}
