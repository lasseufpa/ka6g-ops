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
# The three testbed layers live in SEPARATE namespaces (changed 2026-09-18):
#   ran      OCUDU gNB
#   core     open5gs (AMF, UPF, ...)
#   tp-net   emulated transport (mininet + ONOS), and its NADs
# They used to share tp-net, so every call site that assumed NS_TP for the gNB
# or the core had to be split. A wrong namespace here does not fail loudly: the
# gate simply reports gate:deps and the remediator is told to leave things
# alone, so the mistake looks like "the testbed is not deployed".
NS_RAN="${NS_RAN:-ran}"                    # OCUDU gNB
NS_CORE="${NS_CORE:-core}"                 # 5G core (open5gs)
NS_TP="${NS_TP:-tp-net}"                   # emulated transport (mininet + ONOS)
NS_RICPLT="${NS_RICPLT:-ricplt}"           # near-RT RIC platform
NS_RICXAPP="${NS_RICXAPP:-ricxapp}"        # RIC xApps
# The Non-Rt RIC: PMS (A1 policy management) and the rAppManager that deploys
# rApps through ONAP ACM. Both are installed by `infra`, not by this loop.
NS_NONRTRIC="${NS_NONRTRIC:-nonrtric}"

GNB_DEPLOY="${GNB_DEPLOY:-ocudu-gnb}"      # ran
CORE_AMF="${CORE_AMF:-open5gs-amf}"        # core
CORE_UPF="${CORE_UPF:-open5gs-upf}"        # core
CORE_SMF="${CORE_SMF:-open5gs-smf}"        # core (SBI peer of the AMF, PFCP peer of the UPF)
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

# gNB log vocabulary — RE-DERIVED FROM THE LIVE TESTBED (2026-09-18), not
# guessed. These are the exact lines observed on a healthy gNB in
# /var/log/ocudu/gnb.log:
#   [CU-CP   ] [I] N2: Connection to AMF on 172.21.6.94:38412 was established
#   [CU-CP   ] [I] Connected to AMF. Supported PLMNs: 00101
#   [E2-CU-CP] [I] E2 Setup procedure successful.
#   [E2-CU-CP] [I] E2AP msg, "successfulOutcome.E2setupResponse", transaction id=0
#
# The OLD E2 pattern was wrong in the dangerous direction: it matched
# "E2: Connection to Near-RT-RIC on <ip>:36421 established", which is only
# SCTP up (the weak claim the README warns about), and did NOT match
# "E2 Setup procedure successful." (the accepted claim). It would have called
# E2 healthy on SCTP alone.
GNB_N2_OK_REGEX="${GNB_N2_OK_REGEX:-N2: Connection to AMF on .* was established|Connected to AMF. Supported PLMNs}"
GNB_E2_OK_REGEX="${GNB_E2_OK_REGEX:-E2 Setup procedure successful|successfulOutcome.E2setupResponse}"
# The weak signal, kept separate and for diagnosis only: SCTP association up.
GNB_E2_SCTP_OK_REGEX="${GNB_E2_SCTP_OK_REGEX:-E2: Connection to Near-RT-RIC on .* established}"
#
# Failure patterns, TIGHTENED after reading the live log. The original
# "timed out" and "E2.*(rejected|failed)" matched lines that are NOT gNB
# connection faults. Observed on a HEALTHY gNB:
#   [RRC  ] [W] ue=0 c-rnti=0x4601: "RRC Setup Procedure" timed out after 2000ms
#   [E2SM-KPM] [E] Failed to pack RIC Indication Message
# Because the log verdict is "most recent event wins", that UE-level RRC
# timeout at line 5833 beat the N2/E2 setup successes at lines 150-577 and
# reported a perfectly healthy gNB as "fail". With the gate enabled that would
# have restarted the gNB on every loop.
#
# A missed real failure degrades to "not detected"; a false failure restarts a
# healthy gNB. When in doubt, stay narrow.
GNB_N2_FAIL_REGEX="${GNB_N2_FAIL_REGEX:-Failed to connect to AMF|N2: .*(failed|refused|unreachable)|NGAP.*(failure|refused)}"
GNB_E2_FAIL_REGEX="${GNB_E2_FAIL_REGEX:-Failed to connect to Near-RT-RIC|E2 Setup (procedure )?failed|RIC Connection Setup Routine.*(failed|unsuccessful)|unsuccessfulOutcome}"

# Startup / configuration failures.
#
# These get their own gate because a restart cannot fix them: the process will
# fail the same way. Restarting on this evidence would be a flap loop that
# never converges, so gate:gnb-crash is deliberately NOT auto-remediated.
GNB_CRASH_REGEX="${GNB_CRASH_REGEX:-(was not expected|Run with --help|terminate called|Segmentation fault|\[FATAL\]|Config file not found|unknown option)}"

# O-RU / fronthaul failure signature observed on the DU when the radio stopped
# delivering uplink User-Plane samples to the DU (2026-12-14: O-RU reported
# Sync State: NOT_SYNCHRONIZED, UEs reached PRACH/RAR but never Msg3):
#   [OFH     ] [W] Sector#0: missed incoming User-Plane uplink messages for slot ...
# A healthy DU logs none of these. Count only the recent tail of the bounded
# log so old warnings do not mark a recovered RU as broken forever; one failed
# Msg3 attempt produces several messages, so the default threshold requires
# repeated failures rather than flagging a single transient miss.
GNB_RU_OFH_MISS_REGEX="${GNB_RU_OFH_MISS_REGEX:-Sector#[0-9]+: missed incoming User-Plane (uplink|PRACH) messages}"
GNB_RU_OFH_MISS_THRESHOLD="${GNB_RU_OFH_MISS_THRESHOLD:-20}"
GNB_RU_OFH_MISS_WINDOW="${GNB_RU_OFH_MISS_WINDOW:-8000}"

# ---------------------------------------------------------------------------
# One gNB, or three? A CU/DU split is three Deployments that each own a different
# set of planes, so a gate that hardcodes the monolithic release name answers a
# question nobody asked: verify-mininet.sh reported "the gNB pod is not Running"
# and skipped, and verify-ric.sh lost its corroboration, on a perfectly healthy
# split (2026-12-12).
#
# The loop already passes "<deploy>:<role>" through GNB_FUNCTION for every gate
# it runs, so resolving it here — once, in the file every gate sources — is what
# makes *all* of them follow the function under test instead of only
# verify-gnb-function.sh. Explicit GNB_DEPLOY / GNB_CONTAINER_NAME / GNB_LOG_FILE
# still win, because this only fills what the caller left unset.
# ---------------------------------------------------------------------------
GNB_FUNCTION="${GNB_FUNCTION:-}"
# Under `set -u` every gate may read GNB_ROLE, so it always has a value. A
# caller that named a role (GNB_ROLE=cu_up, no GNB_FUNCTION) keeps it as the
# override -- `GNB_ROLE_GIVEN` is "did anybody ask for a specific role?".
GNB_ROLE_GIVEN="${GNB_ROLE_GIVEN:-${GNB_ROLE:-}}"
GNB_ROLE="${GNB_ROLE:-monolithic}"

# _gnb_function_select — resolve GNB_FUNCTION into the Deployment, container and
# log path this function has.
#
# Called at every gate run, not once at source time: remediate.sh --auto loops
# over the functions in one process, and the expectations (container name, log
# file) differ per function.
_gnb_function_select() {
    local role="${GNB_FUNCTION:-}"
    GNB_CONTAINER_NAME="${GNB_FUNCTION_CONTAINER:-}"
    GNB_LOG_FILE="${GNB_FUNCTION_LOG:-}"

    if [ -n "$role" ]; then
        GNB_DEPLOY="${role%%:*}"
        role="${role##*:}"
    fi
    GNB_ROLE="${role:-${GNB_ROLE_GIVEN:-monolithic}}"

    case "$GNB_ROLE" in
        monolithic)
            : "${GNB_CONTAINER_NAME:=ocudu-gnb}"
            : "${GNB_LOG_FILE:=/var/log/ocudu/gnb.log}"
            ;;
        cu_cp|cu-cp)
            GNB_ROLE=cu_cp
            : "${GNB_CONTAINER_NAME:=ocudu-cu-cp}"
            : "${GNB_LOG_FILE:=/var/log/ocudu/cu_cp.log}"
            ;;
        cu_up|cu-up)
            GNB_ROLE=cu_up
            : "${GNB_CONTAINER_NAME:=ocudu-cu-up}"
            : "${GNB_LOG_FILE:=/var/log/ocudu/cu_up.log}"
            ;;
        du)
            : "${GNB_CONTAINER_NAME:=ocudu-du}"
            # The DU starts a fresh directory per process start and keeps a
            # `current` symlink to it, so the path is resolved at run time.
            # "auto" is a sentinel, not a path: an EMPTY value would be replaced
            # by the monolithic default below, which does not exist in a split
            # DU image.
            : "${GNB_LOG_FILE:=auto}"
            ;;
        *)
            printf 'gnb function: unknown role "%s" in GNB_FUNCTION="%s" ' \
                "$GNB_ROLE" "$GNB_FUNCTION" >&2
            printf '(monolithic|cu_cp|cu_up|du)\n' >&2
            return 1
            ;;
    esac
    export GNB_DEPLOY GNB_ROLE GNB_CONTAINER_NAME GNB_LOG_FILE
    return 0
}

if [ -n "$GNB_FUNCTION" ] || [ -n "$GNB_ROLE_GIVEN" ]; then
    _gnb_function_select || exit 2
fi

# Container names in the OCUDU pod. The gNB and the O1 adapter are separated by
# name because they fail for completely different reasons, and during O1
# adaptation work the adapter crash-looping is an expected state rather than a
# runtime fault — reporting it as "the gNB is broken" would be misleading.
GNB_CONTAINER_NAME="${GNB_CONTAINER_NAME:-ocudu-gnb}"
O1_CONTAINER_NAME="${O1_CONTAINER_NAME:-ocudu-o1-adapter}"

# ---------------------------------------------------------------------------
# Where the OCUDU gNB actually writes its log — NOT stdout.
#
# The container config sets
#     log.filename: /var/log/ocudu/gnb.log
#     metrics.autostart_stdout_metrics: true
# so `kubectl logs` returns ONLY the periodic metrics table. None of the
# N2/E2/crash lines are on stdout. The original log-based gates therefore read
# a log with no N2 or E2 text in it at all and could never pass.
#
# The file grows UNBOUNDED here (~74 GB after ~24 h, flooded by
# "[OFH] missed incoming User-Plane uplink messages" warnings), so it must
# NEVER be read whole. gnb_log_lines() reads a bounded head (the startup
# section, where N2/E2 setup happens) plus a bounded tail (recent events).
# ---------------------------------------------------------------------------
GNB_LOG_FILE="${GNB_LOG_FILE:-/var/log/ocudu/gnb.log}"
GNB_LOG_HEAD="${GNB_LOG_HEAD:-8000}"
GNB_LOG_TAIL="${GNB_LOG_TAIL:-8000}"

# SCTP peer ports, read from the live gNB config (cu_cp.amf.port / e2.port):
#   172.21.6.94:38412    open5gs-amf (core)
#   10.233.16.5:36422    service-ricplt-e2term-sctp-alpha (ricplt)
# N2 is SCTP to the AMF; E2 is SCTP to e2term.
GNB_N2_PEER_PORT="${GNB_N2_PEER_PORT:-38412}"

# e2term_service_port -- the SCTP Service port the gNB must dial.
#
# Derived, never typed. The port is a property of the installed near-RT RIC: a
# reinstall from a different ric-dep release moved this testbed from 36421 to
# 36422, and a gate pinned to the old number reports "E2 down" while the gNB log
# says "E2 Setup procedure successful" and the xApps are receiving indications.
# 36421 stays as the fallback for a cluster where the Service cannot be read.
E2TERM_SVC="${E2TERM_SVC:-service-ricplt-e2term-sctp-alpha}"
E2TERM_NS="${E2TERM_NS:-ricplt}"

e2term_service_port() {
    local port=""
    if command -v kubectl >/dev/null 2>&1; then
        port="$(kubectl -n "$E2TERM_NS" get service "$E2TERM_SVC" \
            -o jsonpath='{.spec.ports[0].port}' 2>/dev/null)"
    fi
    printf '%s' "${port:-36421}"
}

GNB_E2_PEER_PORT="${GNB_E2_PEER_PORT:-$(e2term_service_port)}"

# e2mgr inventory-name prefixes for the split OCUDU gNB E2 functions.
GNB_E2_EXPECTED_NODE_PREFIXES="${GNB_E2_EXPECTED_NODE_PREFIXES:-gnb_ gnbc_ gnbd_}"

# Repeated failures for one xApp subscription target are actionable. A single
# failed attempt is tolerated while the xApp's retry/reconciliation runs.
XAPP_SUB_FAILURE_WINDOW="${XAPP_SUB_FAILURE_WINDOW:-5m}"
XAPP_SUB_FAILURE_THRESHOLD="${XAPP_SUB_FAILURE_THRESHOLD:-3}"
# The KPM xApp flushes XAPP_HEALTH every 60 s and labels an interval with no
# indications NO_INDICATIONS, so the gap between two OK reports is normally
# 60 s but grows to several intervals during an indication burst boundary.
#
# Measured on the live testbed over 3 h (2026-10-17): worst gap between OK
# reports was 240 s for each E2 function prefix. At the previous 5m default
# that left 60 s of margin, and a window landing just after a 4-minute gap
# reported gate:xapp-health for a perfectly healthy xApp — observed once in a
# trial Workflow at 19:03 and gone again two minutes later. 10m leaves 2.5x
# margin. The cost is detection latency: a KPM xApp that stops writing metrics
# is reported up to 10m later, which matches the CronWorkflow's 10-minute
# period. A dead pod is still caught immediately by the pod check, and repeated
# subscription failures are still judged on their own 5m window.
XAPP_HEALTH_WINDOW="${XAPP_HEALTH_WINDOW:-10m}"
# How long a freshly started xApp must live before its health is JUDGED.
#
# The first XAPP_HEALTH line appears only after one flush interval (60 s), and
# the worst gap measured between OK records is 240 s, so a pod that is a few
# seconds old has no record to find — and "no record in a 10-minute window" is
# then a statement about the pod's AGE, not its health. Observed live: a
# restart-free KPM xApp reported gate:xapp-health 61 s after it started and was
# healthy two minutes later.
#
# Under an acting loop that matters twice over: the verdict restarts the xApp,
# because remediate.sh rolls the Deployment, which resets the very clock the
# verdict was measuring. The loop is bounded (300 s cooldown per target, 3
# restarts per hour, then "needs a human"), so it cannot spin forever — but it
# would restart a healthy xApp once per pass until the budget runs out.
#
# So below this age verify-xapp.sh answers `skipped` instead: the check does not
# apply yet. `assert-healthy` tolerates that verdict, and remediate.sh never
# acts on it. A dead process is still caught immediately (the init-failure check
# runs first), and a real fault is judged normally once the pod is older.
# 180 s = three flush periods. Set to 0 to always judge.
XAPP_HEALTH_MIN_AGE="${XAPP_HEALTH_MIN_AGE:-180s}"

# xapp_too_young <started-at-rfc3339> <min-age> — true when the pod is younger
# than <min-age>, i.e. when its health must NOT be judged yet.
#
# Separated from verify-xapp.sh so the decision can be tested without a cluster:
# the interesting cases are a timestamp in the future or unparseable (never
# "too young" — a broken clock must not mask a real fault), a zero threshold
# (always judge), and the boundary itself.
xapp_too_young() {
    local started="$1" min_age age
    min_age=$(duration_seconds "$2") || return 1
    [ "${min_age:-0}" -gt 0 ] || return 1
    [ -n "$started" ] || return 1
    age=$(( $(date +%s) - $(date -d "$started" +%s 2>/dev/null || echo 0) ))
    [ "$age" -ge 0 ] && [ "$age" -lt "$min_age" ]
}

# younger_than <startTime> <duration> — the same rule, named for the general case
# now that more than one component needs it (the rApp gate judges an A1 loop the
# same way the xApp gate judges a health record: an empty window on a pod that
# just started measures its age, not its health).
younger_than() {
    xapp_too_young "$@"
}

# ---------------------------------------------------------------------------
# InfluxDB — the KPM xApp's write target, and therefore a REAL dependency of
# the xApp gate.
#
# Why it is its own layer: when InfluxDB's storage engine stalls, the xApp is
# perfectly healthy (it still receives and decodes KPM indications) but every
# write returns HTTP 500 `unexpected error writing points to database:
# timeout`. verify-xapp.sh used to call that `gate:xapp-health`, so the
# remediator restarted the xApp three times, burned its budget, and left the
# loop red forever — while the xApp was never the broken component.
#
# The probe is READ-ONLY: it samples InfluxDB's own Prometheus counters on
# /metrics twice and looks at the DELTA. It never writes a probe point, so the
# gate stays inside the "gates do not write" rule.
NS_DB="${NS_DB:-database}"                          # InfluxDB namespace
INFLUXDB_STS="${INFLUXDB_STS:-influxdb2}"           # StatefulSet in $NS_DB
INFLUXDB_SVC="${INFLUXDB_SVC:-influxdb2}"           # Service in $NS_DB
INFLUXDB_PORT="${INFLUXDB_PORT:-8086}"
INFLUXDB_URL="${INFLUXDB_URL:-http://${INFLUXDB_SVC}.${NS_DB}.svc.cluster.local:${INFLUXDB_PORT}}"
# The storage engine gives each write 10 s by default
# (--storage-write-timeout). A write slower than that is already at the edge.
INFLUX_SLOW_WRITE_SECONDS="${INFLUX_SLOW_WRITE_SECONDS:-10}"
# Two /metrics samples this far apart; the gate compares the counters.
INFLUX_PROBE_SECONDS="${INFLUX_PROBE_SECONDS:-20}"
# How many failed/slow writes inside one probe window make it a gate failure.
# The KPM xApp writes once per E2 node per indication interval (~10 s), so a
# healthy testbed produces 0-1 in 20 s and a wedged engine produces 2-6.
INFLUX_WRITE_FAIL_THRESHOLD="${INFLUX_WRITE_FAIL_THRESHOLD:-2}"
# Client-side write errors in the xApp log that mean "InfluxDB is the fault",
# not "the xApp is the fault". Deliberately narrow: only the write path.
#
# A SHORTER window than XAPP_HEALTH_WINDOW on purpose. Once the DB recovers,
# the old errors sit in the 10m log window and would keep classifying a healthy
# xApp as `gate:xapp-influx` for another 10 minutes; 3m is long enough to
# corroborate a real stall (the xApp writes every ~10 s) and short enough to
# stop blaming the dependency as soon as it works again.
XAPP_INFLUX_ERROR_WINDOW="${XAPP_INFLUX_ERROR_WINDOW:-3m}"
XAPP_INFLUX_ERROR_THRESHOLD="${XAPP_INFLUX_ERROR_THRESHOLD:-2}"

# How much of the CURRENT container log to read when looking for an init
# failure. The traceback is the first thing written and the xApp log grows
# without bound afterwards, so this is a bounded head read, never a tail.
XAPP_INIT_LOG_BYTES="${XAPP_INIT_LOG_BYTES:-65536}"

# ---------------------------------------------------------------------------
# rApp (Non-Rt RIC side). The rApp is NOT a Helm release this repository
# deploys: a TOSCA CSAR is handed to the rAppManager, which primes it and has
# ONAP ACM deploy its chart. So "is it healthy" has three layers:
#
#   1. the Non-Rt RIC that deploys and feeds it  (rAppManager + PMS)
#   2. the Deployment the ACM created            (named after the rApp release)
#   3. the A1 control loop inside it             (a PUT to PMS every 10 s)
#
# Layer 3 is the one that matters and the only one nothing else looks at: all
# pods Ready + a CSAR uploaded looks identical whether or not a single policy
# ever reached the RIC.
# ---------------------------------------------------------------------------
# StatefulSet names, not Service names: the rAppManager Service is `rappmanager`
# on this cluster and `rappmanager-exposed` in the upstream examples, so a gate
# must not depend on that spelling.
RAPP_MANAGER_STS="${RAPP_MANAGER_STS:-rappmanager}"
RAPP_PMS_STS="${RAPP_PMS_STS:-policymanagementservice}"
# The Deployment(s) the ACM creates — one per deployed rApp, space separated.
RAPP_DEPLOYS="${RAPP_DEPLOYS:-slicing-rapp}"
# shellcheck disable=SC2034
RAPP_DEPLOY_FIRST="${RAPP_DEPLOY_FIRST:-${RAPP_DEPLOYS%% *}}"
# The loop PUTs once per iteration, so a 3-minute window holds ~18 samples.
# Judging on one sample would flap with a single rejected PUT.
RAPP_POLICY_WINDOW="${RAPP_POLICY_WINDOW:-3m}"
RAPP_POLICY_MIN_OK="${RAPP_POLICY_MIN_OK:-1}"
# Repeated PMS errors inside the window are actionable even if some succeeded
# (the rApp retries every 10 s, so a healthy one produces none at all).
RAPP_POLICY_ERROR_THRESHOLD="${RAPP_POLICY_ERROR_THRESHOLD:-3}"
# A pod younger than this cannot have produced a sample yet: an empty window
# would measure its age. Same rule, and the same reason, as the xApp gate.
RAPP_POLICY_MIN_AGE="${RAPP_POLICY_MIN_AGE:-180s}"
# The rApp log grows without bound (one line per iteration), so the read is
# bounded as well as time-limited.
RAPP_LOG_BYTES="${RAPP_LOG_BYTES:-262144}"
# The rApp's own success/failure lines (src/policy_manager.py). A failure is
# either the PUT being rejected or the startup checks that stop the loop.
RAPP_POLICY_OK_REGEX="${RAPP_POLICY_OK_REGEX:-Updated policy [0-9]+ threshold now:}"
RAPP_POLICY_ERROR_REGEX="${RAPP_POLICY_ERROR_REGEX:-Error in connection to PMS|Failed to create or update the policy|No RICs returned by PMS|Unable to get }"

# SDL key namespaces — VERIFIED on the live testbed (see README):
#   {e2Manager},RAN:<inventoryName>   one key per E2 node the RIC has registered
#   {submgr_e2SubsDb},<id>            one key per E2 subscription
# These are the authoritative signals: the xApp reads node state from the SDL,
# so if it is not there the xApp will never subscribe, no matter what e2mgr's
# REST API says. Redis globs support * ? [..]; braces are literal.
#
# NOTE the nested quotes around each default. A literal `}` inside an UNQUOTED
# ${VAR:-...} default terminates the expansion early:
#     "${V:-{e2Manager},RAN:*}"   ->   "{e2Manager,RAN:*}"
# bash stops at the first unquoted `}`, so the value became the glob plus the
# leftover text, and every re-source appended another ",RAN:*}". This file is
# deliberately re-sourceable and verify-all.sh sources it once per sub-script,
# so the gate ended up matching "{e2Manager,RAN:*},RAN:*},RAN:*}" against the
# SDL, found nothing, and reported a healthy, fully-populated RIC as gate:sdl.
SDL_NODE_PATTERN="${SDL_NODE_PATTERN:-"{e2Manager},RAN:*"}"
SDL_SUBS_PATTERN="${SDL_SUBS_PATTERN:-"{submgr_e2SubsDb},*"}"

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
# The DU is healthy (F1-C/E2 up) but the O-RU is not delivering uplink OFH
# User-Plane. Restarting the DU/CU cannot fix an unsynchronized/absent O-RU.
# shellcheck disable=SC2034
V_GATE_RU="gate:ru"
# The host linuxptp synchroniser is missing, not ready, or not locked. This is
# a radio-clock fault, not a gNB fault: restarting the DU/CU cannot fix it and
# it commonly manifests as gate:ru because the O-RU loses sync without PTP.
# shellcheck disable=SC2034
V_GATE_PTP="gate:ptp"
# The linuxptp namespace could not be read because of step-pod RBAC.
# shellcheck disable=SC2034
V_GATE_PTP_DEPS="gate:ptp-deps"
# shellcheck disable=SC2034
V_UNKNOWN="unknown"
# InfluxDB layer (the KPM xApp's write target). Kept as tokens because
# remediate.sh dispatches on them.
# shellcheck disable=SC2034
V_GATE_INFLUX_DEPS="gate:influx-deps"
# shellcheck disable=SC2034
V_GATE_INFLUX_WRITE="gate:influx-write"
# The xApp is receiving/decoding, but its writes to InfluxDB fail. This is a
# DEPENDENCY verdict: the xApp must not be restarted for it while the DB gate
# is the one failing.
# shellcheck disable=SC2034
V_GATE_XAPP_INFLUX="gate:xapp-influx"

# --- rApp / Non-Rt RIC ------------------------------------------------------
# The Non-Rt RIC is missing or unreadable: nothing to judge, needs a human.
# shellcheck disable=SC2034
V_GATE_RAPP_DEPS="gate:rapp-deps"
# The rAppManager itself is not ready — the rApp cannot be deployed without it.
# shellcheck disable=SC2034
V_GATE_RAPPMANAGER="gate:rappmanager"
# The rApp's Deployment (created by the ACM) is absent or not available.
# shellcheck disable=SC2034
V_GATE_RAPP_POD="gate:rapp-pod"
# The rApp runs but its A1 control loop is not succeeding (PMS rejects/refuses).
# shellcheck disable=SC2034
V_GATE_RAPP_A1="gate:rapp-a1"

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

# ns_exists <ns> — can this step see that layer's namespace at all?
#
# Deliberately NOT `kubectl get namespace <ns>`. That is a CLUSTER-scoped read
# and this ServiceAccount only ever gets namespaced Roles (see argo/rbac.yaml).
# Run by hand as a cluster-admin it succeeded; inside a step pod it failed with
# "forbidden", so ns_exists returned false and EVERY gate answered `unknown`
# in-cluster while the same gate answered `healthy` from a shell. The workflow
# then burned its whole retry budget retrying a question it could never answer.
#
# A namespaced read answers what the gates actually ask — "is this layer
# deployed, and can I read it?" — using only verbs the SA already has: pods is
# granted in every layer namespace, and `kubectl -n N get pods` fails with
# `namespaces "N" not found` when N is absent.
#
# Do NOT "harden" this with --request-timeout. In a step pod there is no
# kubeconfig, only the mounted SA token, and ANY non-zero --request-timeout
# makes kubectl lose the API server and fall back to localhost:8080:
#
#   couldn't get current server API group list: Get
#   "http://localhost:8080/api?timeout=10s": dial tcp [::1]:8080: connect: refused
#
# Measured in a pod with this image: --request-timeout=0 is fine; 10s, 1m and
# bare 10 all fail, in any argument position. With a kubeconfig on the host it
# is harmless, so a gate run by hand cannot catch this — only a pod can.
ns_exists() {
    local err
    err=$(kubectl -n "$1" get pods -o name 2>&1 1>/dev/null) && return 0
    # Report WHY: "not deployed" and "not permitted" need different fixes.
    log_err "cannot read namespace '$1': ${err%%$'\n'*}"
    return 1
}

# deploy_exists <ns> <name>
deploy_exists() {
    kubectl -n "$1" get deploy "$2" >/dev/null 2>&1
}

# sts_exists <ns> <name>
sts_exists() {
    kubectl -n "$1" get sts "$2" >/dev/null 2>&1
}

# sts_pods <ns> <name> — the LIVE (Running, not terminating) pods of a
# StatefulSet, one per line.  <name> must be the exact StatefulSet name: the
# match is `<name>-<ordinal>`, so a similarly named release cannot leak in.
sts_pods() {
    kubectl -n "$1" get pods \
        -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"\t"}{.status.phase}{"\t"}{.metadata.name}{"\n"}{end}' 2>/dev/null \
        | awk -F'\t' -v n="$2" '
            $1 == "" && $2 == "Running" && index($3, n "-") == 1 {
                rest = substr($3, length(n) + 2)
                if (rest ~ /^[0-9]+$/) print $3
            }'
}

# sts_ready <ns> <name> — every replica is ready, and there is at least one.
# The StatefulSet may still be rolling; `replicas` is what the release asked
# for, so a partially ready fleet is NOT ready.
sts_ready() {
    local ns="$1" name="$2" ready want
    want=$(kubectl -n "$ns" get sts "$name" -o jsonpath='{.spec.replicas}' 2>/dev/null)
    ready=$(kubectl -n "$ns" get sts "$name" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
    [ -n "$want" ] && [ "${want:-0}" -gt 0 ] && [ "${ready:-0}" -ge "$want" ]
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

# find_pod <ns> <substr> — a LIVE pod whose name contains <substr>
#
# "Live" matters: a pod that is Terminating keeps phase=Running and keeps
# matching the name, and `kubectl logs` on it returns the OLD container's log.
# Observed 2026-10-28 — right after an xApp restart the gate read the
# terminating replica and kept reporting the previous process's death, i.e. it
# blamed a fresh pod for the faults of its predecessor. So: prefer
# phase=Running with no deletionTimestamp; fall back to the first name match
# (Pending/CrashLoopBackOff pods still need to be reported, not hidden).
find_pod() {
    local ns="$1" sub="$2" pod
    pod=$(kubectl -n "$ns" get pods \
            -o jsonpath='{range .items[*]}{.status.phase}{"\t"}{.metadata.deletionTimestamp}{"\t"}{.metadata.name}{"\n"}{end}' 2>/dev/null \
        | grep -F -- "$sub" \
        | awk -F'\t' '
            $3 == "" { next }
            $1 == "Running" && $2 == "" { print $3; exit }
            { if (first == "") first = $3 }
            END { if (first != "") print first }' \
        | head -n1)
    if [ -z "$pod" ]; then
        pod=$(kubectl -n "$ns" get pods -o jsonpath='{.items[*].metadata.name}' 2>/dev/null \
            | tr ' ' '\n' | grep -F -- "$sub" | head -n1)
    fi
    printf '%s' "$pod"
}

# pod_is_running <ns> <substr> — true when at least one matching pod is Running
pod_is_running() {
    local ns="$1" sub="$2" phase
    phase=$(kubectl -n "$ns" get pods -o jsonpath="{range .items[*]}{.metadata.name}{'='}{.status.phase}{'\n'}{end}" 2>/dev/null \
        | grep -F -- "$sub" | grep -c '=Running')
    [ "${phase:-0}" -gt 0 ]
}

# xapp_init_failure <ns> <pod> — did the xApp's own process die during
# framework init, leaving a container that only LOOKS alive?
#
# ricxappframe allocates an inotify instance (inotify_simple) inside
# RMRXapp.__init__. When that call fails, the Python process raises and stops
# running the xApp's logic, but the RMR library's own threads keep writing
# `N/RMR [INFO] sends: ...` every 30 s. The container therefore stays Running
# and `pod_is_running` is TRUE for what is really a zombie: no subscriptions,
# no indications, no control traffic, and no XAPP_HEALTH lines to judge.
#
# Observed 2026-10-28 on both xApps (`OSError: [Errno 24] No file descriptors
# available` at inotify_init1) after the host exhausted
# fs.inotify.max_user_instances. Nothing in the pod phase could see it, so the
# gates reported the absence of lifecycle markers as `unknown` — a verdict the
# workflow cannot act on — and the loop stayed red until a human noticed.
#
# The traceback is the FIRST thing in the container log, hence a bounded head
# read (--limit-bytes). Deliberately narrow to resource-exhaustion signatures:
# a generic "Traceback" in a startup banner is not proof of a dead process.
# Prints the matching line(s) and returns 0 when found, 1 otherwise.
xapp_init_failure() {
    local ns="$1" pod="$2" out
    out=$(kubectl -n "$ns" logs "$pod" --limit-bytes="$XAPP_INIT_LOG_BYTES" 2>/dev/null) || return 1
    [ -n "$out" ] || return 1
    grep -a -m3 -E 'inotify_init1|OSError: \[Errno 24\]|No file descriptors available' <<< "$out"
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
# InfluxDB write-path probes — READ-ONLY.
#
# InfluxDB exposes Prometheus counters on /metrics. Two label sets matter for
# the KPM write path:
#
#   http_api_request_duration_seconds_bucket{...,path="/api/v2/write",
#       response_code="500",le="+Inf"}          <- writes the server ABORTED
#   http_api_request_duration_seconds_bucket{...,path="/api/v2/write",
#       le="+Inf"} - ...{...,le="10"}           <- writes slower than 10 s
#
# The counters are cumulative, so a single reading is meaningless; the gate
# samples twice and judges the DELTA. Nothing is written by the gate.
# ---------------------------------------------------------------------------
influx_metrics() {
    http_get "${INFLUXDB_URL}/metrics" "$NS_DB" "$INFLUXDB_STS"
}

# _influx_bucket_sum <metrics-text> <le-value> [<response_code>]
_influx_bucket_sum() {
    awk -v want="$2" -v code="$3" '
        index($0, "http_api_request_duration_seconds_bucket{") == 1 &&
        index($0, "path=\"/api/v2/write\"") {
            if (code != "" && index($0, "response_code=\"" code "\"") == 0) next
            if (match($0, /le="[^"]*"/)) {
                le = substr($0, RSTART + 4, RLENGTH - 5)
                if (le == want) sum += $NF
            }
        }
        END { printf "%d", sum + 0 }
    ' <<< "$1"
}

# influx_write_failures <metrics-text> — cumulative aborted write requests
# (HTTP 500 on /api/v2/write, any client).
influx_write_failures() {
    _influx_bucket_sum "$1" '+Inf' 500
}

# influx_storage_counter <metrics-text> <metric-name> — sum a cumulative
# counter across its label sets.
influx_storage_counter() {
    awk -v name="$2" '
        index($0, name "{") == 1 { sum += $NF }
        END { printf "%d", sum + 0 }
    ' <<< "$1"
}

# influx_writer_timeouts <metrics-text> — the storage engine's own count of
# writes it abandoned after --storage-write-timeout.
#
# THIS is the authoritative wedge signal. It increments even when the client
# gave up first (the xApp's 10 s timeout is shorter than the 20 s the server
# takes to return its 500), which is why the HTTP 500 counter alone missed the
# failure while the xApp was failing on every single write. Measured on the
# wedged instance (2026-10-24): +8 in 25 s, i.e. one per xApp write.
influx_writer_timeouts() {
    influx_storage_counter "$1" storage_writer_timeouts
}

# influx_slow_writes <metrics-text> — cumulative write requests that took >10 s.
influx_slow_writes() {
    local inf ten
    inf=$(_influx_bucket_sum "$1" '+Inf' '')
    ten=$(_influx_bucket_sum "$1" '10' '')
    printf '%d' $(( inf - ten ))
}

# influx_sts_ready — is the InfluxDB StatefulSet ready with a pod?
influx_sts_ready() {
    local ns="$1" name="$2" ready
    ready=$(kubectl -n "$ns" get sts "$name" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
    [ -n "$ready" ] && [ "${ready:-0}" -gt 0 ]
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

# failing_container <signals> — name of the first container that is currently
# failing to start, else empty. Historical restart counts and last termination
# reasons do not make a currently-ready container unhealthy.
failing_container() {
    local lines="$1" name line

    name=$(printf '%s' "$lines" \
        | grep -E 'waiting=(CrashLoopBackOff|RunContainerError|CreateContainerConfigError|ImagePullBackOff|ErrImagePull)' \
        | head -n1 | cut -d' ' -f1)
    [ -n "$name" ] && { printf '%s' "$name"; return 0; }

    while IFS= read -r line; do
        [ -n "$line" ] || continue
        case "$line" in
            *ready=false*last=OOMKilled*)
                printf '%s' "${line%% *}"
                return 0
                ;;
        esac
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

# sdl_node_count — E2 nodes the RIC has written to the SDL.
# This is what the xApp's sdlGetNodeBList() reads.
sdl_node_count() { sdl_count "$SDL_NODE_PATTERN"; }

# sdl_subs_count — E2 subscriptions recorded by submgr.
#
# It proves a subscription happened without depending on submgr's REST port,
# which could not be confirmed. It lives HERE, not in verify-ric.sh, because
# verify-xapp.sh needs it too and the workflow runs every gate as its OWN
# process: verify-xapp.sh sources only lib.sh, so a helper defined in another
# gate simply does not exist for it. When this lived in verify-ric.sh the call
# was "command not found", the count came back EMPTY, and verify-xapp.sh
# reported `gate:xapp-sub` — blaming the xApp for a defect in the gate.
sdl_subs_count() { sdl_count "$SDL_SUBS_PATTERN"; }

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

# nad_config <namespace> <name> — raw CNI config of a NetworkAttachmentDefinition.
#
# The namespace is a parameter because NADs are namespace-scoped and follow
# their pods: the gNB's are in `ran`, the core's in `core`, the emulated
# transport's in `tp-net`.
nad_config() {
    local out rc
    out=$(kubectl -n "$1" get net-attach-def "$2" -o jsonpath='{.spec.config}' 2>&1)
    rc=$?
    if [ "$rc" -ne 0 ]; then
        # NOT `2>/dev/null`. Swallowing this error turned "forbidden" into an
        # empty config, and an empty config made the transport gate report
        # `skipped` — a verdict assert-healthy tolerates. A missing RBAC rule
        # therefore read as "this check does not apply" and the emulated fabric
        # went unverified while the reconcile loop stayed green.
        log_err "cannot read net-attach-def $1/$2: ${out%%$'\n'*}"
        return 1
    fi
    printf '%s' "$out"
}

# first_addr_from_nad <namespace> <name> — the first address in the NAD's
# ipam.addresses.
#
# The stored spec.config keeps the original formatting, i.e. pretty-printed
# across several lines with a space after the colon, so it is minified FIRST.
# Without that, the pattern silently matches nothing and every endpoint resolves
# to the empty string.
#
# Parsed from the addresses array specifically, because the same blob also
# contains route destinations and gateways that would otherwise match first.
first_addr_from_nad() {
    nad_config "$1" "$2" \
        | tr -d ' \t\n' \
        | grep -oE '"addresses":\[[^]]*\]' \
        | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' \
        | head -n1
}

# mininet_mode <namespace> <nad-name> — prints "mininet", "direct" or ""
# (unknown). Decided from the NAD, which is declarative and does not depend on
# any pod being executable: only the mininet address plan uses 10.0.2.x /
# 10.0.3.x.
# mininet_mode <ns> <nad> — 'mininet' | 'direct'.
#
# Prints nothing and returns 0 when the NAD is readable but its mode is not one
# we recognise. Returns non-zero when the NAD could not be read at all, which
# the caller must not confuse with "there is no transport here".
mininet_mode() {
    local cfg
    cfg=$(nad_config "$1" "$2") || return 1
    [ -n "$cfg" ] || return 1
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
    out=$(kubectl -n "$NS_CORE" exec "deploy/$CORE_AMF" -- \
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
# ---------------------------------------------------------------------------
# gNB log access — reads the FILE inside the container, with stdout as fallback.
#
# The gNB writes its real log to GNB_LOG_FILE (a hostPath), and that file is the
# authoritative source: it is complete (setup lines are at the top) and it is
# what the container itself considers its log.  Bounded head + tail, in that
# order, so that a line-number comparison still means "earlier line = earlier
# event".
#
# Why the file is read with `kubectl exec` and not `kubectl logs`: the exec runs
# INSIDE the pod, so this works from any machine that has cluster access — the
# admin host does not need the hostPath itself.
#
# Fallback: if the file is missing or unreadable inside the container (a
# different gNB implementation, a chart that does not mount the hostPath), the
# same evidence is taken from the container's stdout and windowed identically.
# It is a best effort — the kubelet rotates stdout (~10 MB), so a long-running
# gNB can lose its startup section — which is why the file stays the primary
# source and the gate says which one it used.
# ---------------------------------------------------------------------------

# gnb_log_source — "file" if GNB_LOG_FILE is readable inside the gNB container,
# else "stdout". Prints nothing when there is no pod to ask.
gnb_log_source() {
    local pod
    pod=$(find_pod "$NS_RAN" "$GNB_DEPLOY")
    [ -n "$pod" ] || return 0
    if kubectl -n "$NS_RAN" exec "$pod" -c "$GNB_CONTAINER_NAME" -- \
        test -r "$GNB_LOG_FILE" >/dev/null 2>&1; then
        echo "file"
    else
        echo "stdout"
    fi
}

# gnb_log_lines_from_stdout — the fallback source, windowed like the file.
#
# `kubectl logs` only returns the current container file, so the head window is
# only as old as the last rotation; the windowing itself is the same (whole log
# when it fits, disjoint head+tail when it does not) so gnb_log_verdict()'s
# line-number comparison keeps its meaning.
gnb_log_lines_from_stdout() {
    local pod tmp
    pod=$(find_pod "$NS_RAN" "$GNB_DEPLOY")
    [ -n "$pod" ] || return 0
    tmp=$(mktemp 2>/dev/null) || return 0
    if ! kubectl -n "$NS_RAN" logs "$pod" -c "$GNB_CONTAINER_NAME" \
        >"$tmp" 2>/dev/null; then
        rm -f "$tmp"
        return 0
    fi
    local seen
    seen=$(head -n $((GNB_LOG_HEAD + GNB_LOG_TAIL)) "$tmp" | wc -l)
    if [ "${seen:-0}" -lt $((GNB_LOG_HEAD + GNB_LOG_TAIL)) ]; then
        cat "$tmp"
    else
        head -n "$GNB_LOG_HEAD" "$tmp"
        tail -n "$GNB_LOG_TAIL" "$tmp"
    fi
    rm -f "$tmp"
}

gnb_log_lines() {
    local pod
    pod=$(find_pod "$NS_RAN" "$GNB_DEPLOY")
    [ -n "$pod" ] || return 0

    if [ "$(gnb_log_source)" = "stdout" ]; then
        probe "gNB log file $GNB_LOG_FILE unreadable in the pod; using the container stdout"
        gnb_log_lines_from_stdout
        return
    fi
    # The head+tail windows must NOT overlap. If they do, every early line is
    # emitted twice and the duplicate lands at a HIGHER line number than the
    # original — so a failure that happened BEFORE a success is scored as
    # happening after it, and gnb_log_verdict() reports "fail" on a healthy gNB.
    # That is reachable in practice: right after a restart the log is shorter
    # than head+tail, which is exactly when the gate is most likely to run.
    # So read the whole file when it fits, and only split when it does not
    # (total > head + tail guarantees the two windows are disjoint). "When it
    # fits" is decided by a BOUNDED read — see the note in the script below;
    # answering it with `wc -l` cost a full scan of a 22.7 GB file per run.
    #
    # SC2016 is expected and intended: the script below is single-quoted so that
    # it is evaluated by the shell INSIDE the container, not by this one.
    # shellcheck disable=SC2016
    kubectl -n "$NS_RAN" exec "$pod" -c "$GNB_CONTAINER_NAME" -- sh -c '
        f="$1"; h="$2"; t="$3"
        # Read at most h+t lines — never the whole file.
        #
        # This used to be `total=$(wc -l < "$f")`, which is O(file). The file
        # is tens of GB (22.7 GB measured on 2026-09-21, and growing), so every
        # gate run read all of it and took minutes instead of seconds, while
        # the cron loop re-ran it on every pass. The bounded head
        # below answers the same question: if it yields FEWER than h+t lines
        # the whole file fits in the window (so `cat` it, and that cat is
        # bounded too); if it yields h+t, the file is at least that long, which
        # is exactly the condition that makes the two windows disjoint.
        seen=$(head -n $((h + t)) "$f" 2>/dev/null | wc -l)
        if [ "${seen:-0}" -lt $((h + t)) ]; then
            cat "$f" 2>/dev/null
        else
            head -n "$h" "$f" 2>/dev/null
            tail -n "$t" "$f" 2>/dev/null
        fi
    ' sh "$GNB_LOG_FILE" "$GNB_LOG_HEAD" "$GNB_LOG_TAIL" 2>/dev/null
}

# gnb_log_verdict <ok-regex> <fail-regex> — ok | fail | absent
# Same "most recent event wins" rule as log_verdict(), over the bounded view.
gnb_log_verdict() {
    local lines last_ok last_fail
    lines=$(gnb_log_lines)
    if [ -z "$lines" ]; then
        echo "absent"
        return
    fi
    last_ok=$(printf '%s\n' "$lines" | grep -nEi -- "$1" | tail -n1 | cut -d: -f1)
    last_fail=$(printf '%s\n' "$lines" | grep -nEi -- "$2" | tail -n1 | cut -d: -f1)
    probe "gnb log last_ok_line=${last_ok:-none} last_fail_line=${last_fail:-none}"
    if [ -z "$last_ok" ]; then
        echo "fail"
    elif [ -n "$last_fail" ] && [ "$last_fail" -gt "$last_ok" ]; then
        echo "fail"
    else
        echo "ok"
    fi
}

# gnb_sctp_peers — the ESTAB SCTP association lines in the gNB's network
# namespace, or empty if unreadable.
#
# This is the cheap CURRENT-STATE signal, and it is preferred over the log for
# liveness on this testbed: the log is ~74 GB and its middle cannot be read in
# bounded time, so a disconnect ten minutes ago would be invisible to
# head+tail. The kernel's socket table has no such blind spot.
gnb_log_grep() {
    gnb_log_lines | grep -nEi -- "$1" | tail -n20 >&2
}

# gnb_ru_ofh_miss_count — count recent OFH warnings that mean the O-RU stopped
# delivering uplink User-Plane to the DU. Uses the already-cached bounded log
# when the gate has one, and falls back to reading it on demand. A broken log
# read yields 0 (never an RU failure on a missing measurement).
gnb_ru_ofh_miss_count() {
    local lines count
    lines="${GNB_LOG_CACHE:-}"
    if [ -z "$lines" ]; then
        lines=$(gnb_log_lines)
    fi
    if [ -z "$lines" ]; then
        printf '0\n'
        return 0
    fi
    count=$(printf '%s\n' "$lines" |
        tail -n "$GNB_RU_OFH_MISS_WINDOW" |
        grep -cEi -- "$GNB_RU_OFH_MISS_REGEX" 2>/dev/null || true)
    printf '%s\n' "${count:-0}"
}

# gnb_ru_ofh_fault — true when the recent DU log contains repeated OFH missing
# User-Plane uplink/PRACH messages, i.e. the O-RU/fronthaul is not delivering
# uplink samples even though the gNB functions themselves are healthy.
gnb_ru_ofh_fault() {
    local count
    count=$(gnb_ru_ofh_miss_count)
    [ "${count:-0}" -ge "$GNB_RU_OFH_MISS_THRESHOLD" ]
}

# gnb_ru_ofh_report — print the actionable RU-specific diagnosis and evidence.
gnb_ru_ofh_report() {
    local count lines
    count=$(gnb_ru_ofh_miss_count)
    log_err "O-RU/fronthaul problem: the DU is receiving no uplink User-Plane from the O-RU."
    log_err "  $count 'missed incoming User-Plane ...' message(s) in the last $GNB_RU_OFH_MISS_WINDOW log lines (threshold $GNB_RU_OFH_MISS_THRESHOLD)."
    log_err "  F1-C and E2 are healthy, so this is the O-RU/radio path — not the DU/CU-CP/CU-UP."
    log_err "  Check the gNB node's local linuxptp synchroniser FIRST (./verify-ptp.sh):"
    log_err "  kubectl -n linuxptp get pods -o wide"
    log_err "  An unlocked/crash-looping linuxptp pod makes the O-RU lose sync and produces"
    log_err "  these OFH misses even though the DU is healthy."
    log_err "  Then check the O-RU: 'show oru-status' and 'show sync-trace'."
    log_err "  Sync State must be SYNCHRONIZED (this failure matches NOT_SYNCHRONIZED)."
    lines="${GNB_LOG_CACHE:-}"
    if [ -n "$lines" ]; then
        printf '%s\n' "$lines" | tail -n "$GNB_RU_OFH_MISS_WINDOW" |
            grep -Ei -- "$GNB_RU_OFH_MISS_REGEX" | tail -n 5 >&2
    fi
}

# gnb_sctp_peers — the raw `ss` SCTP output for the gNB, or non-zero if the
# measurement could not be taken at all.
gnb_sctp_peers() {
    local pod
    pod=$(find_pod "$NS_RAN" "$GNB_DEPLOY")
    [ -n "$pod" ] || return 1
    kubectl -n "$NS_RAN" exec "$pod" -c "$GNB_CONTAINER_NAME" -- ss -H -an -A sctp 2>/dev/null
}

# gnb_sctp_peer_state <peer-port> — prints "up", "down" or "unknown".
#
# "unknown" means no measurement was taken (exec failed, `ss` missing, RBAC
# denied). It is kept distinct from "down" on purpose: scoring a broken
# measurement as a failure would restart a healthy gNB — the same class of bug
# the README records for pod_ping ("a broken measurement must never be reported
# as packet loss").
gnb_sctp_peer_state() {
    local port="$1" out
    if ! out=$(gnb_sctp_peers); then
        printf 'unknown'
        return 0
    fi
    if printf '%s\n' "$out" | grep -E 'ESTAB' | grep -qE "[:.]${port}[[:space:]]*$"; then
        printf 'up'
    else
        printf 'down'
    fi
}

# gnb_sctp_peer_up <peer-port> — boolean convenience wrapper.
gnb_sctp_peer_up() { [ "$(gnb_sctp_peer_state "$1")" = "up" ]; }

# ---------------------------------------------------------------------------
# AMF-side N2 witness — a SECOND opinion on whether an N2 association is real.
#
# WHY (2026-12-07): the kernel keeps an association ESTABLISHED after the peer
# has gone away, as long as nothing tears the socket down. On 2026-12-07 the gNB
# held an `ESTAB` N2 association for hours while the AMF reported ZERO gNBs and
# logged `gNB-N2[172.21.6.96] connection refused` against every reconnect. The
# gNB's neighbour table still pointed at the MAC of a PREVIOUS AMF pod, so its
# reconnect loop timed out and the dead socket was never closed. Both gates
# called that `healthy`, and the reconcile loop restarted nothing.
#
# So /proc/net/sctp/assocs is necessary but NOT sufficient: it proves a socket,
# not an attachment. The AMF is the only side that knows:
#
#   * its Prometheus gauge `gnb` is the number of gNB contexts it holds. It is
#     read from inside the AMF pod on 127.0.0.1 (Service ClusterIPs do not work
#     for these APIs here — see the RIC notes) and it is a CURRENT STATE.
#   * its log records, per gNB address, `gNB-N2 accepted[<ip>]` and
#     `gNB-N2[<ip>] connection refused!!!` (the latter is emitted when a second
#     NGAP association arrives from an address the AMF already holds).
#
# A broken measurement must never become a failure verdict: every helper here
# distinguishes "the AMF says no" from "the AMF could not be asked".
# ---------------------------------------------------------------------------
AMF_METRICS_PORT="${AMF_METRICS_PORT:-9090}"
# Window used for the per-address log check. Long enough to cover a reconcile
# pass and a retry, short enough that the read stays bounded.
AMF_N2_WINDOW="${AMF_N2_WINDOW:-30m}"

# amf_gnb_count — the AMF's registered-gNB count, or empty when it cannot be read.
amf_gnb_count() {
    local out
    out=$(kubectl -n "$NS_CORE" exec "deploy/$CORE_AMF" -- \
        curl -s --max-time 4 "http://127.0.0.1:${AMF_METRICS_PORT}/metrics" 2>/dev/null) || return 1
    [ -n "$out" ] || return 1
    printf '%s\n' "$out" | awk '$1 == "gnb" { print $2; found = 1 } END { exit(found ? 0 : 1) }'
}

# amf_n2_verdict <gnb-n2-ip> — accepted | refused | absent | unknown
#
#   accepted  the most recent AMF event for that address is an N2 acceptance
#   refused   the most recent one is an NG Setup refusal (stale AMF context)
#   absent    no event for that address in the window (a long-lived attach logs
#             nothing, so the log alone cannot judge it)
#   unknown   the AMF log could not be read
amf_n2_verdict() {
    local ip="$1" lines last_ok last_bad
    [ -n "$ip" ] || { printf 'unknown'; return 0; }
    lines=$(kubectl -n "$NS_CORE" logs "deploy/$CORE_AMF" --since="$AMF_N2_WINDOW" 2>/dev/null) ||
        { printf 'unknown'; return 0; }
    [ -n "$lines" ] || { printf 'absent'; return 0; }
    # grep -F on the address: the AMF colours its log, and a dotted address in a
    # regex matches more than intended.
    last_ok=$(printf '%s\n' "$lines" | grep -nF "gNB-N2 accepted[$ip]" | tail -n1 | cut -d: -f1)
    last_bad=$(printf '%s\n' "$lines" | grep -nF "gNB-N2[$ip] connection refused" | tail -n1 | cut -d: -f1)
    if [ -z "$last_ok" ] && [ -z "$last_bad" ]; then
        printf 'absent'
    elif [ -n "$last_bad" ] && { [ -z "$last_ok" ] || [ "$last_bad" -gt "$last_ok" ]; }; then
        printf 'refused'
    else
        printf 'accepted'
    fi
}

# gnb_n2_is_stale — "yes" | "no" | "unknown"
#
# Answers exactly the question the SCTP table cannot: does the AMF agree that
# this gNB is attached? "yes" is only returned on evidence from the AMF, and the
# zero-gNB case is sampled TWICE (a gNB that is completing NG Setup right now
# shows a live association with zero registered contexts for a moment), so a
# startup is not mistaken for a stale socket.
gnb_n2_is_stale() {
    local ip verdict count
    ip="${GNB_N2_ADDR:-$(first_addr_from_nad "$NS_RAN" "$NAD_GNB_N2" 2>/dev/null)}"
    verdict=$(amf_n2_verdict "$ip")
    log "AMF N2 witness: addr=${ip:-unknown} verdict=$verdict"
    if [ "$verdict" = "refused" ]; then
        log_err "the AMF is refusing this gNB's NG Setup (gNB-N2[$ip] connection refused)"
        log_err "  it still holds a context for that address, so the new association is dropped"
        printf 'yes'
        return 0
    fi
    if ! count=$(amf_gnb_count); then
        log_warn "cannot read the AMF gNB count — judging N2 on the SCTP table alone"
        printf 'unknown'
        return 0
    fi
    if [ "$count" = "0" ]; then
        sleep "${GNB_N2_RECHECK:-3}"
        count=$(amf_gnb_count) || { printf 'unknown'; return 0; }
        if [ "$count" = "0" ]; then
            log_err "the AMF reports 0 registered gNBs while this gNB has an N2 association"
            printf 'yes'
            return 0
        fi
    fi
    log "AMF gNB count=$count"
    printf 'no'
}

# ---------------------------------------------------------------------------
# Core-internal reachability: AMF -> SMF (SBI) and SMF -> UPF (PFCP).
#
# WHY (2026-12-09): every Open5GS NF gets a NEW pod IP whenever it is recreated
# (any rollout), and a peer that already discovered it keeps dialling the old
# address. Observed live: the SMF was recreated and came back as 10.233.77.170,
# while the AMF kept dialling 10.233.76.194 for 17 h:
#
#   [sbi] WARNING: [7] Failed to connect to 10.233.76.194 port 7777: No route to host
#   [amf] ERROR: Cannot receive SBI message
#   [amf] WARNING: [suci-...] DL NAS transport / NG context has already been removed
#   [amf] ERROR: nas_5gs_send_back_gsm_message: Expectation `rv == OGS_OK' failed
#
# Every pod was Running, so the pod-level checks stayed green and the reconcile
# loop reported Succeeded while no UE could establish a PDU session.
#
# The judgement is deliberately narrow. A failure line names ONE address, and it
# is only a fault when that address is NOT the live address of the peer today --
# that excludes the normal startup race (an NF dialling a peer that is still
# coming up), which names an address that is alive moments later.
# ---------------------------------------------------------------------------
CORE_SBI_WINDOW="${CORE_SBI_WINDOW:-10m}"
CORE_SBI_PORT="${CORE_SBI_PORT:-7777}"
CORE_PFCP_PORT="${CORE_PFCP_PORT:-8805}"

# core_pod_ips — every pod IP currently in the core namespace, one per line.
core_pod_ips() {
    kubectl -n "$NS_CORE" get pods \
        -o jsonpath='{range .items[*]}{.status.podIP}{"\n"}{end}' 2>/dev/null \
        | grep -E '^[0-9]+\.' || true
}

# deploy_pod_ip <ns> <pod-name-substring> — the pod IP of the LIVE pod.
#
# A Terminating replica keeps its IP until the sandbox is gone, and right after a
# rollout BOTH the old and the new pod answer to the same name prefix. Taking the
# first match then reports the address that is being retired, which would make
# `amf_sbi_stale` compare against the very address the AMF is complaining about
# and answer "no" — silently cancelling the detection. Same rule as find_pod().
deploy_pod_ip() {
    kubectl -n "$1" get pods \
        -o jsonpath='{range .items[*]}{.status.phase}{"\t"}{.metadata.deletionTimestamp}{"\t"}{.status.podIP}{"\t"}{.metadata.name}{"\n"}{end}' 2>/dev/null \
        | grep -F -- "$2" \
        | awk -F'\t' '
            $4 == "" { next }
            $1 == "Running" && $2 == "" && $3 != "" { print $3; exit }
            { if (first == "" && $3 != "") first = $3 }
            END { if (first != "") print first }'
}

# _peer_from_log <port> — the LAST peer address on stdin that a connect failure
# names. Two shapes, both from Open5GS:
#   "Failed to connect to <ip> port <port>: No route to host"   (SBI client)
#   "... association with peer [<ip>]:<port> failed"            (PFCP client)
# Split out from the kubectl calls so the parsing is testable offline.
_peer_from_log() {
    local port="$1"
    sed -nE \
        -e "s/.*Failed to connect to ([0-9]{1,3}(\.[0-9]{1,3}){3}) port ${port}([^0-9].*)?$/\1/p" \
        -e "s/.*peer \[([0-9]{1,3}(\.[0-9]{1,3}){3})\]:${port}([^0-9].*)?$/\1/p" \
        | tail -n1
}

# amf_sbi_stale — "yes" | "no" | "unknown"
#
#   yes      the AMF names an SBI peer that is not a live pod while the SMF
#            itself HAS a live address -> the pointer is stale, nothing is
#            actually broken, and an AMF restart fixes it
#   no       no failure, or the named address is the SMF's live address
#   unknown  the AMF names a dead peer and the SMF has no address at all
#            (the SMF is the broken half, not the pointer)
amf_sbi_stale() {
    local log dead smf_ip
    log=$(kubectl -n "$NS_CORE" logs "deploy/$CORE_AMF" --since="$CORE_SBI_WINDOW" 2>/dev/null) || {
        printf 'unknown'; return 0; }
    dead=$(printf '%s\n' "$log" | _peer_from_log "$CORE_SBI_PORT")
    [ -n "$dead" ] || { printf 'no'; return 0; }
    smf_ip=$(deploy_pod_ip "$NS_CORE" "$CORE_SMF")
    if [ -z "$smf_ip" ]; then
        log_warn "the AMF cannot reach $dead:$CORE_SBI_PORT and $CORE_SMF has no pod IP"
        printf 'unknown'; return 0
    fi
    if [ "$dead" = "$smf_ip" ]; then
        log_warn "the AMF logged trouble reaching $dead:$CORE_SBI_PORT, but that IS the SMF's"
        log_warn "  live address — not a stale pointer, so a restart is not the answer"
        printf 'no'; return 0
    fi
    log "AMF is dialling ${dead}:${CORE_SBI_PORT}; the SMF is at ${smf_ip}"
    printf 'yes'
}

# smf_pfcp_stale — same question for the SMF -> UPF leg. "yes" when the SMF
# names a dead PFCP peer while the UPF has a live address.
smf_pfcp_stale() {
    local log dead upf_addr
    log=$(kubectl -n "$NS_CORE" logs "deploy/$CORE_SMF" --since="$CORE_SBI_WINDOW" 2>/dev/null) || {
        printf 'unknown'; return 0; }
    dead=$(printf '%s\n' "$log" | _peer_from_log "$CORE_PFCP_PORT")
    [ -n "$dead" ] || { printf 'no'; return 0; }
    upf_addr=$(deploy_pod_ip "$NS_CORE" "$CORE_UPF")
    if [ -z "$upf_addr" ]; then
        log_warn "the SMF cannot reach $dead:$CORE_PFCP_PORT and $CORE_UPF has no pod IP"
        printf 'unknown'; return 0
    fi
    if [ "$dead" = "$upf_addr" ]; then
        log_warn "the SMF logged PFCP trouble with $dead, but that IS the UPF's live address"
        printf 'no'; return 0
    fi
    log "SMF is dialling ${dead}:${CORE_PFCP_PORT}; the UPF is at ${upf_addr}"
    printf 'yes'
}

gnb_n2_log_ok() { [ "$(gnb_log_verdict "$GNB_N2_OK_REGEX" "$GNB_N2_FAIL_REGEX")" = "ok" ]; }
gnb_e2_log_ok() { [ "$(gnb_log_verdict "$GNB_E2_OK_REGEX" "$GNB_E2_FAIL_REGEX")" = "ok" ]; }

# ---------------------------------------------------------------------------
# gNB-side RIC Control acknowledgement — the CCC gate's independent witness.
#
# WHY THIS EXISTS (2026-10-27): rtmgr's generateXappRoutes() adds a
# RIC_CONTROL_ACK and RIC_CONTROL_FAILURE route (message type 12041/12042) for
# EVERY non-platform xApp, unconditionally — see pkg/rpe/rpe.go in
# o-ran-sc/ric-plt-rtmgr. RMR then selects ONE destination for a 12041 message,
# so on a RIC with more than one xApp the control ACK is NOT guaranteed to
# reach the xApp that sent the request.
#
# Measured live: the KPM xApp logged `HWXapp.default_handler called for msg
# type = 12041` ~6x/min (i.e. it received the CCC ACKs) while the CCC xApp saw
# none, even though the gNB logged `Sending E2 RIC Control Acknowledge` for
# every request. The CCC gate called that `gate:ccc-ack`, the workflow spun on
# a fault no restart could fix, and the verdict flipped back to healthy when a
# later route regeneration happened to put the CCC route first.
#
# The gNB log is the only place that proves the RAN ACCEPTED the control, so
# the gate falls back to it before blaming the control path.
#
#   gnb_control_ack_window <duration>       (300, 5m, 1h, ...)
#       prints "<full|partial> <count>". Non-zero exit when unreadable.
#       "full" means the bounded tail starts at or before the window, so a
#       count of 0 IS evidence. "partial" means the tail is shorter than the
#       window, so 0 proves nothing (do not report a failure on it).
# ---------------------------------------------------------------------------
CCC_GNB_ACK_TAIL="${CCC_GNB_ACK_TAIL:-300000}"
CCC_GNB_ACK_REGEX="${CCC_GNB_ACK_REGEX:-Sending E2 RIC Control Acknowledge}"

# duration_seconds <N|Ns|Nm|Nh> — the gates take Argo-style durations (5m,
# 1h) but shell arithmetic needs seconds. A failed parse here silently turns
# the window into a huge one (the whole bounded tail), which would make the
# gate claim the gNB acknowledged something hours ago.
duration_seconds() {
    local d="$1" n
    case "$d" in
        *s) n="${d%s}" ;;
        *m) n="${d%m}" ;;
        *h) n="${d%h}" ;;
        *)  n="$d" ;;
    esac
    # Validate the numeric part BEFORE printf: `printf '%d' bogu` prints 0 and
    # exits 0, which would silently turn a typo into a zero-length window.
    case "$n" in
        ''|*[!0-9]*) return 1 ;;
    esac
    case "$d" in
        *s) printf '%d' "$n" ;;
        *m) printf '%d' $(( n * 60 )) ;;
        *h) printf '%d' $(( n * 3600 )) ;;
        *)  printf '%d' "$n" ;;
    esac
}

gnb_control_ack_window() {
    local window pod cutoff
    window=$(duration_seconds "${1:-300}") || return 1
    pod=$(find_pod "$NS_RAN" "$GNB_DEPLOY")
    [ -n "$pod" ] || return 1
    cutoff=$(TZ=UTC printf '%(%Y-%m-%dT%H:%M:%S)T' $(( $(date +%s) - window )))
    # bash's %(...)T, not `date -d @epoch`: the step image is Alpine/busybox,
    # whose date does not reliably accept an @epoch argument.
    # The script is expanded by the shell INSIDE the container; \$1 must stay
    # literal for awk, while the three variables are expanded here.
    kubectl -n "$NS_RAN" exec "$pod" -c "$GNB_CONTAINER_NAME" -- sh -c "
        tail -n $CCC_GNB_ACK_TAIL $GNB_LOG_FILE 2>/dev/null |
        awk -v c=$cutoff '
            # The first line of a bounded tail is not always a timestamped log
            # record (startup banners and wrapped lines exist), so take the
            # first line that LOOKS like one. Anchored, no interval braces:
            # busybox/mawk support of {n} is not worth relying on.
            !first && \$1 ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T/ { first = \$1 }
            \$1 >= c && /$CCC_GNB_ACK_REGEX/ { n++ }
            END {
                if (first == \"\") { print \"partial 0\"; exit }
                printf \"%s %d\\n\", (first <= c ? \"full\" : \"partial\"), n + 0
            }'
    " 2>/dev/null
}

# gnb_claims_e2 — is the gNB CLAIMING E2 connectivity?
#
# Deliberately the SCTP association, not the accepted-setup log line: "E2
# connected" in the gNB log means SCTP up + E2 Setup Request sent, and that is
# precisely the "claim" verify-ric.sh corroborates from the RIC side. Using the
# socket table makes the predicate current-state instead of depending on a line
# that scrolled away in a multi-gigabyte file.
gnb_claims_e2() {
    local st
    st=$(gnb_sctp_peer_state "$GNB_E2_PEER_PORT")
    case "$st" in
        up)   return 0 ;;
        down) return 1 ;;
        *)    [ "$(gnb_log_verdict "$GNB_E2_SCTP_OK_REGEX" "$GNB_E2_FAIL_REGEX")" = "ok" ] ;;
    esac
}
