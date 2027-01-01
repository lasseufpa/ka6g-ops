# ka6g-testbed ops

Runtime supervision for the ka6g testbed: **verify gates** that check whether each
layer is *actually working* (not merely `Running`), and an ordered, gated
remediation loop driven by **Argo Workflows**.

This is the "keep everything running correctly" half of the testbed. It does not
deploy the testbed — deployment stays with the Helm charts in the sibling
submodules (see the top-level `README.md` for the order).

---

## Why this exists

Kubernetes readiness in this testbed does not mean "working":

| Component | Its probe proves | Not proven |
| --- | --- | --- |
| `ocudu-gnb` | `pgrep gnb` — the process exists | N2 attach, E2 setup, RF |
| `open5gs-amf` | TCP connect on the SBI port | NGAP/NG setup, N2 |
| `ricplt-e2term` | exec on the RMR data port | any E2 node connected |
| `ricplt-e2mgr` | `ric/v1/health/alive` | node registry populated |
| `ricplt-submgr` | `ric/v1/health/ready` | subscriptions exist |
| `ricplt-dbaas` | Redis answers PING | SDL contains E2 nodes |

So a pod can be `Running` **and `Ready`** while the layer is broken. Worse, the
layers disagree: the gNB can report E2 "connected" while the RIC has not
registered the node, because "connected" in the gNB log only means *SCTP up +
E2 Setup Request sent*. The E2 node only becomes visible to an xApp once the
chain

```
gNB --SCTP--> e2term --RMR--> e2mgr --SDL--> dbaas --sdlGetNodeBList--> xApp --POST--> submgr
```

has all succeeded. Each hop fails independently, and each component's own probe
only covers its own hop.

The gates below check that chain from the **authoritative side** at each step,
and the first failing gate names the remediation.

**Which gNB does a gate look at?** `GNB_FUNCTION="<deploy>:<role>"` (roles
`monolithic`, `cu_cp`, `cu_up`, `du`), resolved once in `lib.sh` so that *every*
gate follows the function under test — not only `verify-gnb-function.sh`. The
loop already passes it per function; by hand:

```bash
GNB_FUNCTION=gnb1-cu-up:cu_up ./scripts/verify-mininet.sh   # transport, from the CU-UP (owns N3)
GNB_FUNCTION=gnb1-cu-cp:cu_cp ./scripts/verify-ric.sh       # E2 corroboration from the CU-CP log
./scripts/verify-ric.sh                                     # monolithic default (ocudu-gnb)
```

Without it every gate assumes the monolithic release name, which on a split
degrades `verify-mininet.sh` to `skipped` ("the gNB pod is not Running") and
strips `verify-ric.sh` of its gNB-side corroboration.

For the split OCUDU deployment, `verify-ric.sh` requires the CU-CP, CU-UP, and
DU inventory prefixes (`gnb_*`, `gnbc_*`, and `gnbd_*`) each to have a
`CONNECTED` match in e2mgr; inventory IDs may change without changing the
function check. `verify-xapp.sh` does not enforce a fixed subscription count:
it gates repeated failures for the same configured subscription target and also
requires at least one successful `XAPP_HEALTH` report within the health window
for each function prefix, showing KPM indications, decoded metric records, and
InfluxDB writes. Idle summary intervals are tolerated when a successful report
also exists in the window. Thus a
running xApp with accepted subscriptions but no indication traffic or metric
writes is not reported healthy. A small number of subscription failures is
tolerated while retry/reconciliation runs. The default threshold is three
distinct failed attempts within five minutes; `XAPP_SUB_FAILURE_THRESHOLD` and
`XAPP_SUB_FAILURE_WINDOW` can override it. Health summaries are checked over
the most recent ten minutes by default; `XAPP_HEALTH_WINDOW` can override it.
Ten, not five: the xApp flushes `XAPP_HEALTH` every 60 s and marks intervals
with no indications `NO_INDICATIONS`, and the measured worst gap between two
`OK` reports on this testbed is 240 s. A five-minute window left only a minute
of margin and reported a healthy xApp as `gate:xapp-health` when it happened to
land just after such a gap.
The final Argo assertion stores its per-gate verdicts and diagnostic details in
the Workflow node output, so failures remain inspectable after step-pod cleanup.

`verify-ccc-xapp.sh` covers the second xApp, the E2SM-CCC slicing controller, and
asks a different question: not "are indications arriving" but "is a
`RICcontrolRequest` leaving the xApp and coming back acknowledged by the gNB".
CCC does not subscribe to E2, so there is no subscription to check and no
`XAPP_HEALTH` marker to parse; the gate uses the control-loop vocabulary
(`control sent successfully to <meid>`, `CCC Control ACK from <meid>`) and
distinguishes four faults that need four different fixes: the gNB does not
advertise E2SM-CCC (`gate:ccc-discovery`), the send never leaves the xApp
(`gate:ccc-control`), it leaves but is not acknowledged (`gate:ccc-ack`), or it
is acknowledged with rejected policies / answered with `RICcontrolFailure`
(`gate:ccc-failure`). It is downstream of KPM and says so: the KPM gate runs
first, and a non-healthy KPM verdict makes this gate answer `skipped` rather
than blame CCC for a fault above it. In dynamic mode (`test_mode: false`) there
is no periodic send, so the gate accepts a healthy KPM→CCC data path with no
control action as `healthy` — and when it can see neither activity nor a
lifecycle marker, it answers `unknown` instead of guessing.

`verify-rapp.sh` covers the rApp, which is the only component here that this
repository does not deploy: a CSAR is handed to the Non-Rt RIC **rAppManager**,
which primes it and has ONAP ACM deploy its chart into `nonrtric`. So the gate
has three layers — the rAppManager and PMS ready (`gate:rapp-deps` /
`gate:rappmanager`), the ACM-created Deployment available (`gate:rapp-pod`), and
the rApp's own A1 loop succeeding (`gate:rapp-a1`). The last one is the point:
every pod can be Ready, the package PRIMED and the Deployment serving while not
a single policy ever reaches the RIC, and nothing else in the loop looks at the
outbound A1 direction at all. The evidence is the rApp's own log — one
`Updated policy <id> threshold now: <n>` per 10 s iteration, read over a bounded
and time-limited window; a pod younger than `RAPP_POLICY_MIN_AGE` answers
`skipped`, so an empty window cannot be mistaken for a stalled loop. Only
`gate:rapp-pod` is actionable: `remediate.sh` restarts the Deployment (the ACM
creates it but does not reconcile it), while a rejected PUT is the PMS's state
and stays report-only, like `gate:ccc-ack`.

### An ACK that goes to another xApp is not a CCC fault

`rtmgr` adds a `RIC_CONTROL_ACK`/`RIC_CONTROL_FAILURE` route (12041/12042) for
**every** non-platform xApp, unconditionally — see `generateXappRoutes()` in
`o-ran-sc/ric-plt-rtmgr` (`pkg/rpe/rpe.go`). RMR delivers a 12041 message to
**one** matching destination, so on a RIC with more than one xApp the ACK can
land in the KPM xApp instead of the CCC xApp. That is exactly what happened on
2026-10-27: the KPM xApp logged `default_handler called for msg type = 12041`
about 6×/min while the CCC xApp saw none, `gate:ccc-ack` fired on roughly half
the reconcile passes, and a later route-table regeneration silently put the CCC
route first again.

Because the fault would otherwise flap forever, the gate now uses the gNB's own
log as an independent witness before reporting `gate:ccc-ack`: it counts
`Sending E2 RIC Control Acknowledge` lines inside the window from a **bounded**
tail of `/var/log/ocudu/gnb.log`, filtered by timestamp. A gNB acknowledgement
with no ACK at the xApp is reported as `healthy` with a warning (the RAN
accepted the control; the ACK was routed elsewhere). `gate:ccc-ack` is kept
only for the case where **neither** side shows an acknowledgement, and
`unknown` when the gNB log tail does not cover the whole window.

Relevant knobs: `CCC_GNB_ACK_WINDOW` (defaults to `CCC_WINDOW`),
`CCC_GNB_ACK_TAIL` (300000 lines) and `CCC_GNB_ACK_REGEX`.

## The restart rule

> **The restart order is the inverse of the state-ownership order.**
> Restarting a component that *owns* E2 state invalidates every component that
> *caches* it. Restarting an owner therefore implies restarting its cachers.

Restarting `e2term` drops SCTP associations, `e2mgr` clears its in-memory node
registry, `dbaas` drops the SDL. After any of those the RIC has forgotten the
gNB — while the gNB still believes it is connected. That is why the gNB must be
bounced *after* the RIC. See [`state-ownership.md`](state-ownership.md).

---

## Layout

```
ops/
├── README.md                       # this file
├── state-ownership.md              # owner → cachers table, the restart rule
├── scripts/
│   ├── lib.sh                      # shared helpers + output contract
│   ├── verify-core.sh              # gate: 5G core N2/N3 present
│   ├── verify-ric.sh               # gates: e2term / e2mgr / sdl / submgr
│   ├── verify-gnb.sh               # gates: gNB pod, N2 attach, E2 setup
│   ├── verify-ptp.sh               # gate: host linuxptp sync locked (O-RU)
│   ├── verify-ueransim.sh          # gate: simulated RAN (UERANSIM fleet), conditional
│   ├── verify-mininet.sh           # gate: emulated transport (OVS + ONOS), conditional
│   ├── verify-influx.sh            # gate: InfluxDB write path (the xApp's target)
│   ├── verify-xapp.sh              # gate: xApp process + E2 subscription
│   ├── verify-ccc-xapp.sh          # gates: E2SM-CCC control send + acknowledgement
│   ├── verify-rapp.sh              # gates: rApp deployed + A1 loop updating policies
│   ├── verify-all.sh               # run every gate locally, print a summary
│   ├── gate-matrix.sh              # every gate as one diffable line (host vs pod)
│   ├── preflight.sh                # can this stack actually apply actions? (read-only)
│   └── remediate.sh                # the disagreement matrix → ordered restarts
├── image/
│   ├── Dockerfile                  # step image: bash, kubectl, curl, jq + scripts
│   └── build.sh                    # build/push to the testbed's local registry
└── argo/
    ├── values.yaml                 # pinned argo-workflows Helm values
    ├── install.sh                  # engine + RBAC + templates (cron opt-in)
    ├── rbac.yaml                   # ka6g-ops SA + namespace-scoped Roles
    ├── workflowtemplate-ops.yaml   # gate / wait / remediate / assert templates
    └── cronworkflow-reconcile.yaml # the loop
```

## Script contract

Every `verify-*.sh` must obey this, because the Argo templates depend on it:

| Stream | Content |
| --- | --- |
| **stdout** | exactly one verdict token, and nothing else |
| **stderr** | all human-readable detail (goes to the pod log / your terminal) |
| exit code | `0` = healthy, `1` = gate failed, `2` = could not determine |

Verdict tokens:

```
healthy

gate:gnb-crash   # the gNB fails to START (bad CLI arg / config) — never auto-remediated
gate:o1-adapter  # a sidecar in the OCUDU pod fails to start — never auto-remediated
gate:gnb-n2      # no satisfactory N2 attach to the AMF
gate:gnb-e2      # the gNB does not report an accepted E2 setup
gate:ptp         # host linuxptp is missing, not ready, or not locked (SLAVE/MASTER,
                 # offset within limit); an unlocked clock makes the O-RU lose sync
                 # and often shows up first as gate:ru — never restart the gNB for it
gate:ru          # the DU/CU are healthy but the O-RU is not delivering uplink OFH
                 # User-Plane (missed incoming User-Plane messages); check the node
                 # linuxptp pod first, then RU PTP sync with `show oru-status` /
                 # `show sync-trace`
gate:core-n2     # the 5G core cannot serve the RAN
gate:core-sbi    # the AMF cannot reach the SMF: it dials an address no pod holds
                 # (an NF was recreated and got a new pod IP; the peer cached the old one)
gate:core-pfcp   # same, for the SMF -> UPF PFCP leg ↔ UEs get sessions and lose them
gate:e2mgr       # the gNB claims E2 ok but one or more expected RIC nodes are not connected
gate:sdl         # the SDL is unreachable, or e2mgr has the node but never wrote it
gate:xapp-sub    # an xApp subscription target repeatedly fails
gate:xapp-health # an E2 function has no recent successful indication/metric writes
gate:xapp-influx # indications decode, but the points do not land in InfluxDB
                 # (a DEPENDENCY verdict: the DB owns the write path)
skipped          # (xApp gate) the xApp is younger than XAPP_HEALTH_MIN_AGE, so it
                 # cannot have flushed a health record yet. Never acted on: the
                 # alternative is blaming — and restarting — a pod for its age.
                 # Set XAPP_HEALTH_MIN_AGE=0 to always judge.
gate:influx-deps  # the InfluxDB StatefulSet is not ready — never auto-remediated
gate:influx-write # the storage engine is aborting/stalling writes (timeouts)
gate:ccc-deps       # the CCC xApp pod is not running — never auto-remediated
gate:ccc-discovery  # the gNB does not advertise E2SM-CCC for the target node
gate:ccc-control    # CCC cannot send, or is enabled but produced no activity
                    # (also: the container is Running while the xApp process
                    # died at framework init — ricxappframe's RMR thread keeps
                    # the log alive, so a restart is the only way to a fresh
                    # process. This used to be `unknown`, which no step acts on)
gate:ccc-ack        # control left the xApp, and NEITHER the xApp nor the gNB
                    # log shows an acknowledgement (an ACK routed to another
                    # xApp is graded healthy, with a warning)
gate:ccc-failure    # RICcontrolFailure, or an ACK reporting rejected policies
gate:deps        # a required pod is not running at all — never auto-remediated

gate:mininet-mode     # gNB and core NADs disagree about the topology
gate:mininet-deps     # the mininet or ONOS pods are not running
gate:mininet-onos     # ONOS sees no switch, or a link is not ACTIVE
gate:mininet-path     # the emulated fabric is not carrying packets
gate:mininet-vantage  # nothing could be measured at all (see the round-trip note)

unknown          # the verdict could not be determined (never triggers action)
skipped          # the check did not apply (never a failure, always printed)
```

Because the verdict is the script's stdout, **every script must be runnable
standalone**:

```bash
./scripts/verify-ric.sh              # verdict on stdout, detail on stderr
./scripts/verify-all.sh              # all gates + summary table
PROBE=1 ./scripts/verify-ric.sh      # dump the raw RIC API responses
```

If the scripts are not correct by hand, nothing built on top of them is.

---

## Install


```bash
cd ops

# 1. Validate the gates by hand FIRST. If these are wrong, nothing above them
#    can be right. See "Limitations" below.
./scripts/verify-all.sh

# 2. Build the step image (bash + kubectl + curl + jq + the scripts).
./image/build.sh

# 3. Install the engine, RBAC, scripts ConfigMap and WorkflowTemplate.
#    The reconcile loop is opt-in so you can observe it before it can act.
INSTALL_CRON=true ./argo/install.sh

# 4. One loop, now, by hand. The `argo` CLI is NOT installed on this cluster,
#    so this is the kubectl equivalent of `argo submit --from cronwf/...`:
kubectl -n argo create -f - <<'YAML'
apiVersion: argoproj.io/v1alpha1
kind: Workflow
metadata: {generateName: ka6g-once-, namespace: argo}
spec:
  workflowTemplateRef: {name: ka6g-ops}
  arguments: {parameters: [{name: dryRun, value: "true"}]}
YAML
```

Refreshing the scripts needs no image rebuild — the ConfigMap is re-read by each
step pod:

```bash
kubectl -n argo create configmap ka6g-ops-scripts \
    --from-file=ops/scripts/ --dry-run=client -o yaml | kubectl apply -f -
```

Useful commands (the `argo` CLI is **not** installed on this cluster, so these
are the `kubectl` equivalents):

```bash
kubectl -n argo get wf                                   # run history
kubectl -n argo get wf --no-headers | wc -l              # how many are retained
kubectl -n argo logs -l workflows.argoproj.io/workflow=<wf> -c main --tail=20
kubectl -n argo get pods                                 # one pod per step
kubectl -n argo get cronworkflow ka6g-reconcile -o yaml  # the loop's live spec

curl -s -o /dev/null -w '%{http_code}\n' \
  http://10.10.61.41:32746/api/v1/workflows/argo         # the UI, see below
```

### Reinstall and upgrade

`install.sh` is `helm upgrade --install` plus the ka6g objects, so it is
idempotent: re-running it **is** the upgrade path, and it is how a `values.yaml`
change (the NodePort, the auth mode, resources) gets applied.

```bash
INSTALL_CRON=true ./argo/install.sh    # re-applies everything, keeps the loop

# or the engine alone, when only argo/values.yaml changed:
helm -n argo upgrade argo-workflows argo/argo-workflows \
    --version 2.0.5 --values argo/values.yaml --wait --timeout 10m
```

The switch is an **environment variable**. `./argo/install.sh UNINSTALL=true`
passes a positional argument the script never reads, so it would quietly
*install* instead of uninstalling — always lead with `UNINSTALL=true ./argo/install.sh`.

### Uninstall — three levels, on purpose

Taking the loop away is safe and reversible; taking the engine away takes the
history with it. They are separate commands rather than one flag, so the
destructive step can never be a typo.

```bash
# 1. the ka6g objects only: RBAC, scripts ConfigMap, WorkflowTemplate,
#    CronWorkflow. The engine keeps running and Workflow history is untouched.
UNINSTALL=true ./argo/install.sh

# 2. the engine too: controller, server, ServiceAccounts, its Roles/RoleBindings.
#    The CRDs SURVIVE — argo/values.yaml sets crds.keep: true — so your Workflow
#    history is still there when you install again.
helm -n argo uninstall argo-workflows

# 3. the CRDs as well. THIS DESTROYS WORKFLOW HISTORY. Clean slate only.
kubectl get crd -o name | grep argoproj.io | xargs -r kubectl delete

# 4. the namespace, for a truly blank slate. Takes the ka6g-ops SA with it.
kubectl delete namespace argo
```

Three things are not cluster objects and survive every level above:

- the step image in the local registry (`10.10.61.41:32000/ka6g-ops:0.1.0`);
- the CRDs, until you do step 3;
- **the restart budgets.** `remediate.sh` writes `ka6g-testbed/restart-budget` as
  an annotation on the deployment it restarted, and those live in `ran` /
  `core` / `ricplt` / `ricxapp` — not in `argo`. Reinstall the whole stack and a
  target that had already spent its attempts is *still* refused, which reads like
  the remediator being broken. Free one with:
  `./scripts/remediate.sh --reset-budget ran:deployment:ocudu-gnb`

### The web UI

The UI is a NodePort rather than a port-forward: a browser page you must keep a
`kubectl port-forward` alive to look at is not workable. `argo/values.yaml` sets

```yaml
server:
  serviceType: NodePort
  serviceNodePort: 32746
  authModes: [client]
```

and a NodePort is served on **every** node's IP:

```
http://10.10.61.41:32746      # ka6g-dev-cp00
http://10.10.61.69:32746      # ka6g-dev-wk01
```

It will ask for a token. **That is deliberate.** The chart default
(`authModes: []`) resolves to `[server]`, where the API trusts anyone who can
reach it and acts with the *server's* permissions. Behind a port-forward that was
acceptable. Behind a NodePort it is not, because a client that can reach this API
can **submit a workflow** — and a workflow runs an arbitrary image as an arbitrary
`serviceAccountName`, including `ka6g-ops`, which may `patch` deployments and
`exec` into pods across `ran`/`core`/`tp-net`/`ricplt`/`ricxapp`. Anonymous API
access would mean anonymous ability to restart the testbed.

Log in by pasting the token into the box on the login page — **including the
`Bearer ` prefix**. That prefix is mandatory, and its absence fails in the most
confusing way possible:

> The UI stores whatever you paste **verbatim** in a cookie named
> `authorization`, and sends **no `Authorization` header at all** — it authenticates
> purely through that cookie. The server parses the cookie as a complete
> authorization value, so it has to read `authorization=Bearer <token>`.
> Paste the bare token and every API call returns
> `401 {"code":16,"message":"token not valid"}`, the SPA quietly redirects back
> to `/login`, and **the UI reports nothing at all** — it just "updates".
> Verified both ways against the running server:
>
> | cookie value | result |
> | --- | --- |
> | `authorization=<token>` | `401`, bounced back to `/login` |
> | `authorization=Bearer <token>` | `200`, workflow list renders, zero 4xx |

The stack ships a non-expiring token for this, and the command below writes it in
the ready-to-paste form, prefix included — so neither the prefix nor a wrapping
terminal can be the problem:

```bash
kubectl -n argo get secret ka6g-ui-token -o jsonpath='{.data.token}' | base64 -d \
  | sed 's/^/Bearer /' > ~/ka6g-argo-ui-token-PASTE-THIS.txt
```

Copy that file's single line out of an **editor**, not a terminal: 900+ characters
through a wrapping terminal is the other way this fails, and it fails the same
silent way. One paste per browser; deleting the Secret revokes the token, and the
login page's **Logout** link clears a value that has gone bad.

`argo-workflows-server` is the right identity for the UI: the chart's Role grants
it exactly `get/list/watch/create/patch/delete` on workflows, workflowtemplates
and cronworkflows in `argo`, plus pods and pods/log — and nothing outside `argo`.
It is *not* `ka6g-ops`, which holds only `workflowtaskresults` and cannot even
read a workflow; as a UI identity that comes up empty, or 403:

```
$ kubectl -n argo create token ka6g-ops --duration=10m       # the wrong SA
$ curl -H "Authorization: Bearer <that token>" \
       http://10.10.61.41:32746/api/v1/workflows/argo
{"code":7,"message":"Permission denied, you are not allowed to list workflows
in namespace \"argo\"."}
```

If a bad token ever gets stored, the login page's **Logout** link clears it —
paste a bad one and every later attempt looks like it fails.

Check which mode you actually got, instead of trusting this page:

```bash
curl -s -o /dev/null -w '%{http_code}\n' \
  http://10.10.61.41:32746/api/v1/workflows/argo
# 401 = a token is required   (authModes: [client])
# 200 = anyone on the network can drive the API (authModes: [server])
```

To leave it open on a network you trust, set `authModes: [server]` and re-apply.
`sso` removes the token step if you ever have an OIDC provider; see the chart's
own README. The NodePort port comes from `server.serviceNodePort` — change it
(30000-32767) if 32746 is taken.

### RBAC model

The `ka6g-ops` ServiceAccount lives in `argo` and gets namespace-scoped Roles
only — `get/list/watch` on pods and logs, `patch` on deployments/statefulsets
(= `rollout restart`), and `delete` on pods. **No ClusterRole, no cluster-admin.**

`argo/values.yaml` sets `singleNamespace: true`, so the workflow controller is
scoped to `argo` with Roles instead of ClusterRoles. The step pods reach into
`ran` (gNB), `core` (open5gs) and `tp-net` / `ricplt` / `ricxapp` using
`ka6g-ops`'s per-namespace Roles; the controller never needs those permissions.

`workflow.rbac.create: true` with `workflow.serviceAccount.name: ka6g-ops`
makes the chart add the Argo-specific `workflowtaskresults` permission to our
SA. Without it, **every step fails before running**:

```
workflowtaskresults.argoproj.io is forbidden: User
"system:serviceaccount:argo:ka6g-ops" cannot create resource "workflowtaskresults"
```

---

## The loop

`cronworkflow-reconcile.yaml` runs every 10 minutes (`concurrencyPolicy: Forbid`,
so two loops can never fight):

```
                      ┌─ RIC ────────┐
                      ├─ stack ×N ───┤   core ──> gNB (per gNB/core pair,
                      ├─ NORI ───────┤              sequential inside the pair)
   one parallel group ├─ sim ────────┤   check ──> fix ──> settle
   of step pods       ├─ InfluxDB ───┤
                      ├─ KPM xApp ───┤
                      └─ CCC xApp ───┘
                              │
                              └─> assert, once per stack ──drift──> remediate once, retry
```

* **`gate`** runs a verify script once. `continueOn: failed: true` so the flow
  branches instead of aborting.
* **`wait`** is the "sometimes I have to wait for it to work" mechanism: the same
  script under `retryStrategy` (12 × ~30 s).
* **`remediate`** runs `remediate.sh <gate>` — the disagreement matrix.
* **`assert-healthy`** repeats all enabled gates after the earlier checks. If
  state became unhealthy in the meantime, it re-derives the current fault with
  `remediate.sh --auto`, applies the same ordered restart cascade once, and
  retries verification with capped backoff. A red workflow therefore means
  **"still broken after the final recovery attempt, needs a human"** — ignore
  the intermediate step colours.

### Why the layers run in parallel

Wall-clock time is dominated by **step pods**, not by the checks: each one pays
40-90 s of scheduling and start-up to run a script that takes seconds. A linear
chain of eight pods is therefore a 4-7 minute pass whatever the gates do, and
adding a layer to that chain costs its full latency.

So the independent layers — RIC, the per-stack chain, NORI, the simulated RAN,
InfluxDB, the two xApps — sit in **one step group**, and only `assert` waits for
all of them. The critical path is the longest branch (the per-stack chain: core
before gNB), so adding the simulator chain costs nothing measurable.

**Measured** (2026-11-23, live testbed, ten step pods incl. the simulated fleet):
a green pass is now **246-358 s**, against **258-516 s** (median 349) for the nine
sequential passes before the change. The remaining cost is pod start-up, not
checking: each step pod needs ~85 s to get its three containers going (`init`,
`wait`, `main`), and `assert-healthy` deliberately re-runs every gate. Faster than
this needs *fewer pods* (e.g. one `containerSet` step running the read-only gates
in a single pod), not more parallelism.

What that trades away, deliberately:

* **Attribution.** The layers no longer report in dependency order, so blame is
  read from the final `assert-healthy` summary (which keeps the ordered script
  list) rather than from whichever step ran first.
* **Remediation overlap.** Two arms can restart their own targets at the same
  moment. They are different objects; the one target two arms share is the OCUDU
  gNB (`gate:e2term` vs `gate:core-n2`), where a second `rollout restart` is a
  no-op on the first one's annotation. The cooldown and the per-target attempt
  budget still bound it.

The per-stack chain stays sequential on purpose: a gNB cannot attach to an AMF
that is not serving, and reporting the gNB first would send you to the wrong
layer.

### Automatic remediation mode

The `remediate.sh` command itself and the reusable `ka6g-ops` WorkflowTemplate
default to report-only (`dryRun: "true"`). The installed
`ka6g-reconcile` CronWorkflow overrides that default with `dryRun: "false"` and
runs every 10 minutes, so its workflows can restart supported targets when a
gate identifies a recoverable fault. The CronWorkflow remains opt-in at
installation time (`INSTALL_CRON=true`).

Automatic remediation is deliberately limited to the gates in "Which gates may
act, and which will not" below. Startup/configuration failures, missing
dependencies, unknown results and Mininet faults are reported but not fixed
automatically. In particular, `gate:gnb-crash` and `gate:o1-adapter` do not
trigger a restart.

To pause writes and return the CronWorkflow to report-only operation, change
`dryRun` to `"true"` in the manifest and re-apply it:

```bash
# edit ops/argo/cronworkflow-reconcile.yaml -> dryRun: "true"
kubectl -n argo apply -f ops/argo/cronworkflow-reconcile.yaml
```

To enable writes again, set it back to `"false"` and re-apply. Editing the
manifest rather than using `kubectl patch` keeps the mode reviewable in Git and
prevents the next `install.sh` from silently reverting the live setting.

The template's `"true"` default is retained as a safety net for manually
submitted workflows that do not pass an explicit `dryRun` argument. The
CronWorkflow's `"false"` override is the deliberate switch for its unattended
loop.

### The write path, and its interlock

`restart_target()` in `remediate.sh` is the **only** write operation in this
entire repository. Everything else — every gate, every probe — is read-only:
`kubectl get`/`logs`, `redis-cli ping` and `--scan` (read-only Redis commands),
and `curl` with `GET` only. There is no `helm`, no `apply`, no `delete`, and no
non-GET HTTP call anywhere in `ops/`.

Because that single write is so consequential, acting requires **both**:

1. `DRY_RUN=false`, **and**
2. running inside a pod (the Argo step — the intended context), **or**
   `ALLOW_LOCAL_APPLY=1` set explicitly.

So `DRY_RUN=false ./scripts/remediate.sh gate:sdl` from a workstation now
*refuses* rather than restarting your core. That guard exists because it is far
too easy to run `DRY_RUN=false` against the wrong kubeconfig context.

To observe the decision logic with zero risk, just leave the default:

```bash
./scripts/remediate.sh --auto        # prints "[DRY-RUN] would restart ..."
./scripts/verify-all.sh              # read-only summary of every gate
```

### Circuit breaker

`remediate.sh` refuses to restart a target that was restarted less than
`MIN_RESTART_INTERVAL` seconds ago (default 300), by reading the
`kubectl.kubernetes.io/restartedAt` annotation. A persistent fault therefore
degrades to "reported, not flapped".

> `kubectl rollout restart` works by writing that annotation, which is *not* in
> Git. Argo **CD** self-heal would strip it back and fight the remediator — one
> reason Argo CD is intentionally not installed here. If you add it later,
> implement an ignore-differences rule for that annotation first.

---

## The transport gate (Mininet + ONOS)

`verify-mininet.sh` answers one question: **is the emulated transport network
actually carrying traffic between the gNB and the core?** It runs only when the
answer could plausibly explain a failure you are already seeing.

### It is conditional, and the condition is in the script

| Verdict | Meaning |
| --- | --- |
| `skipped` | Not in mininet mode, or another gate owns the failure (core down, gNB crash-looping) |
| `gate:mininet-mode` | gNB and core NADs disagree about the topology — deterministic, no traffic needed |
| `gate:mininet-deps` | The `mininet` or `onos-onos` pod is not Running |
| `gate:mininet-onos` | ONOS reports no available switch, or a link is not `ACTIVE` |
| `gate:mininet-path` | A direction that was tested loses packets |
| `gate:mininet-vantage` | Neither the gNB probe nor the round trip standing in for it could run — see below |

A transport fault is a plausible explanation for *a gNB that cannot attach while
the core is healthy*, and for nothing else. So the trigger is: mininet mode on
both sides, core Running, the gNB container not crash-looping, and the gNB
reporting no satisfactory N2 attach. Anything else returns `skipped`.

The conditionality lives in the script rather than in an Argo `when` expression
deep so that you can test the same judgement by hand:

```bash
./scripts/verify-mininet.sh            # conditional, as the workflow runs it
FORCE=1 ./scripts/verify-mininet.sh    # always run the full check
MININET_TRIGGER_ON_GNB=0 ./scripts/verify-mininet.sh   # only definitive signals
```

### Mode detection is declarative

The mode is read from the NetworkAttachmentDefinitions, not from the pods: only
the mininet address plan uses `10.0.2.x` / `10.0.3.x`, so the NADs alone decide.
That means the gate works even when the gNB cannot be exec'd into, and a mode
mismatch is caught without sending a single packet.

### Why the vantage point matters

The RAN-side and core-side gateways (`10.0.2.254`, `10.0.3.254`, `172.21.6.200`,
`172.21.8.200`) live **on the Mininet pod itself**. A ping between the Mininet pod
and either endpoint is therefore a same-subnet check that never enters the
emulated fabric. Only **gNB pod ↔ core pod** traffic tests it, so those are the
only four probes used:

```
AMF -> gNB n2      UPF -> gNB n3        (measured from the stable core pods)
gNB -> AMF n2      gNB -> UPF n3        (measured from the gNB pod)
```

The measured RTT is itself evidence: on this testbed the N2 path costs ~95 ms and
the N3 path ~15 ms, which is the emulated network's injected latency. A `0.1 ms`
result would mean the traffic shortcut past Mininet.

The first two are sufficient on their own, because each is a *round trip* and so
exercises both directions of its address pair. The last two are extra measurements
that the gNB pod can usually not perform at all — see the next section.

### The gNB→core direction is covered by the round trip

The `ocudu-gnb` container has no `ping`, and during the O1 work it is not always
exec-able; the `ocudu-o1-adapter` container shares the pod's network namespace and
is used as a fallback, but it crash-loops. The gNB→core direction is therefore
normally probed **indirectly** — and that is sound, not a workaround:

> An ICMP echo is a **round trip**. `AMF -> gNB n2` sends its request core→gNB and
> receives the reply **gNB→core**, through the gNB's own routing table and out the
> interface a gNB-originated packet would use. A passing round trip already proves
> that address pair works BOTH ways.

A gNB-originated echo would only repeat that from a second source address on the
same interface. So when the gNB-side probe is unavailable:

| round trip core→gNB | gNB→core probe | counted as |
| --- | --- | --- |
| passes | unavailable | **covered** — logged as such, not treated as untested |
| fails | unavailable | a failure of that pair |
| unavailable | unavailable | `gate:mininet-vantage` (genuinely unmeasured) |

On a healthy fabric `FORCE=1 ./scripts/verify-mininet.sh` therefore reports
`healthy`, both RTTs included as evidence. The pessimism is kept exactly where it
still protects us: only an explicit `ok` counts as a pass, and a pair whose round
trip did *not* pass stays unmeasured rather than being assumed fine.

> **A broken measurement must never be reported as packet loss.** An earlier
> revision of `pod_ping` scored a failed `kubectl exec` as a lost ping and
> reported a perfectly healthy path as broken. The converse rule applies too: a
> missing `ping` binary is a limitation of the *tool*, so it is neither reported
> as a fault nor assumed away — it is replaced by a measurement that does mean
> something.

If you want the direct probe as well, add `iputils` to the gNB image or run a
prober pod attaching the same NADs. Both are changes to other repos, and both
would add a *second* measurement of a path already verified rather than new
coverage.

### Nothing here is auto-remediated yet

All five transport verdicts map to *needs a human* in `remediate.sh`. The Mininet
topology is re-created from a `hostPath` tree on the worker at pod start, so a
blind restart is as likely to make things worse as better. The natural candidate
to promote first is `gate:mininet-path` → restart `mininet`, then the gNB — but
only after you have watched a restart fix it more than once.

## The simulated-RAN gate (UERANSIM)

A scenario may deploy its radio in software: `kind: ueransim` entries in
`testbed.yaml` become one Helm release per (namespace, core) with N simulated
gNBs and their UE pods (`testbed.mixed.example.yaml` is a real gNB and a fleet on
one core). None of the other gates can judge it — there is no E2, no radio
hardware, and a UERANSIM pod is a **StatefulSet**, so `verify-gnb.sh` does not
even find it.

`verify-ueransim.sh` answers one question: **is every simulated gNB in the
configured fleet ready and serving UEs?**

```bash
SIM_RELEASES='[{"ns":"sim","release":"ueransim-core1",
                 "gnbs":[{"id":"sim-1","ues":10}]}]' ./scripts/verify-ueransim.sh
```

The fleet is **input, not discovery**. `runner render` writes the same JSON into
the workflow's `sims` parameter, so the gate cannot grow a habit of checking
whatever happens to be running: a release the config no longer describes is not
silently ignored, it is not looked at — and the loop's `simGate` is `"false"`, so
the chain does not run at all.

### Three layers, in order

| check | verdict | what it means |
| --- | --- | --- |
| release readable, StatefulSets exist | `gate:ueransim-missing` | `apply` recreates them; a restart cannot create an object |
| every replica ready | `gate:ueransim-pod` | the gNB probe is NGAP-up **and** an SCTP association with the AMF; a UE pod's is "every `nr-ue` process I own is running" |
| a `uesimtun*` interface exists | `gate:ueransim-ues` | registered and got a PDU session, not merely started |

The third is the one that matters. A ready UE pod says the processes are alive;
it says nothing about the UE having registered. `uesimtun` exists only after the
SMF created the session, so without it a fleet whose subscribers were never
provisioned (wrong IMSI block, subscriber Job not run) looks perfectly healthy —
which is exactly the failure a simulator-only scenario produces.

### What it will not do

`gate:ueransim-missing` and `gate:ueransim-deps` are **needs a human**: an absent
release is a fact about the scenario, not a fault, and restarting a StatefulSet
that does not exist cannot change it. Only the ready and session verdicts reach
`fix-sim`, which restarts the statefulset whose pods are unready (or the UE one
whose UEs have no session) — re-derived from live state, so a healthy member of
the fleet is never bounced alongside a broken one.

The namespace needs the same Role the `ran` namespace gets; `runner render`
already emits it for every gNB namespace, simulated ones included.

The step pods mount `/scripts` from the `ka6g-ops-scripts` **ConfigMap**, so the
script only exists inside the loop after `ops/argo/install.sh` has refreshed it —
the image needs rebuilding only if a new *tool* is required (`jq` is already in
it, and `verify-ueransim.sh` needs nothing else).

## Going live

Everything up to this point *observes*. This section is about the switch that
makes the stack *act*, and about the rails that make acting safe.

### The four prerequisites

Ask the stack itself rather than reading this list:

```bash
./scripts/preflight.sh          # read-only: kubectl get, auth can-i, registry GETs
```

It checks the namespaces, that the step image is pullable, that Argo is
installed, that **the step ServiceAccount can perform every action in the
matrix**, that the scripts ConfigMap is not stale, and which mode the loop is in.
Exit 0 means "the stack can act"; non-zero prints the exact blockers.

The same four things, done by hand:

```bash
# 1. the step image (scripts arrive via the ConfigMap, the image supplies tools)
./image/build.sh

# 2. Argo Workflows + RBAC + ConfigMap + WorkflowTemplate (cron stays opt-in)
INSTALL_CRON=true ./argo/install.sh

# 3. confirm, now that everything exists
./scripts/preflight.sh

# 4. verify mode before enabling the unattended loop
#    current CronWorkflow setting: dryRun: "false" (supported fixes enabled)
#    set it to "true" in argo/cronworkflow-reconcile.yaml to pause writes
```

The RBAC check is not decorative. This testbed has already produced the failure
it catches: the gNB and core gates worked when run by hand as cluster-admin and
failed inside Argo with `forbidden`, because after the namespace split the step
ServiceAccount had no Roles for `ran` or `core`. A permission gap is invisible
until the moment it matters.

#### A gate can pass by hand and still lie inside the workflow

`auth can-i` asks the right question but never RUNS anything, so it cannot catch
a gate whose answer depends on *how* kubectl is invoked. Three failures of that
shape have already happened here, and every one of them was silent:

| What | By hand | Inside a step pod |
| --- | --- | --- |
| `ns_exists` used a CLUSTER-scoped `get namespace` | `healthy` | `unknown` — the SA has no ClusterRole |
| `--request-timeout=<non-zero>` | fine | kubectl loses the API server and dials `localhost:8080` |
| a NAD read was denied and its error discarded | `skipped` | `skipped` — but for the wrong reason |

The third is the dangerous one. `skipped` is a verdict `assert-healthy`
*accepts*, so a missing RBAC rule read as "this check does not apply" while the
emulated fabric went unverified and the loop stayed green.

The question that matters is therefore not "does this gate work" but **"does
this gate answer the same thing where it will actually run"**. Ask it directly:

```bash
./scripts/preflight.sh --smoke
```

`--smoke` runs `gate-matrix.sh` in a real step pod with the real ServiceAccount
and diffs every verdict against the same script run here; a verdict that differs
is a blocker. Both sides run the same file, so the list of gates cannot drift
between them. It creates one short-lived pod in `argo` and deletes it — without
`--smoke`, preflight stays strictly read-only and says so in a warning.

Two details keep the comparison honest:

- `gate-matrix.sh` includes a forced (`FORCE=1`) transport run. Without it the
transport gate skips itself whenever nothing points at the fabric, and a broken
NAD read would look exactly like a healthy fabric.
- A gate's COST must never scale with data that grows without bound. The gNB gate
  once read a 22.7 GB log on every call — an O(file) `wc -l` used only to ask
  whether two line windows overlapped — which took minutes and ran again on
  every pass of the loop. Deciding that question with a bounded read took it to
  6 s.

#### `when` must quote a verdict

Verdict tokens contain a colon (`gate:deps`). Argo substitutes the value and then
parses the whole string as a boolean expression, so an unquoted comparison
turns into `gate:deps != healthy` and fails to parse:

```
failed to resolve references: Expected boolean evaluation for 'gate:deps != healthy'
```

The step errors and the whole workflow dies — but only when a gate actually
FAILS, which is exactly when the remediation is supposed to run. Colon-free
verdicts (`healthy`, `skipped`, `unknown`) parse fine either way, so a healthy
testbed hides this completely. Write:

```yaml
when: "'{{steps.check-ric.outputs.parameters.verdict}}' != 'healthy'"
```

Do **not** quote the boolean parameters: `{{workflow.parameters.gnbGate}} == true`
must stay bare, or `'true' == true` compares a string to a bool. `preflight.sh`
checks both rules statically, and `kubectl apply --dry-run=server` cannot — it
takes either form happily.

#### The first install is slow, and helm's default timeout is too short

`quay.io` throughput on this cluster is about **85–110 KB/s** — not a typo, and
10x worse than it first appears. Measured from the pulls this install actually
performed:

| Image | Size | Pull time | Throughput |
| --- | --- | --- | --- |
| `argo-workflows-crdinstaller` | 22 MB | 3m19s | 111 KB/s |
| `argocli` (server) | 76 MB | 14m58s | 85 KB/s |
| `workflow-controller` | 50 MB | 8m53s (23m51s *including waiting*) | 94 KB/s |

Helm's `--wait` default is 5 minutes, so the first `install.sh` reports
`Error: context deadline exceeded` while the Deployments are still in
`ContainerCreating`.

**Nothing is broken when this happens.** Helm exits but the kubelet keeps
pulling, so the install completes on its own. The release is left marked
`failed`, which a re-run clears:

```bash
kubectl -n argo rollout status deploy/argo-workflows-workflow-controller --timeout=20m
kubectl -n argo rollout status deploy/argo-workflows-server --timeout=20m
INSTALL_CRON=true ./argo/install.sh     # now fast: images are cached
```

Or avoid the wait entirely with `HELM_WAIT=false ./argo/install.sh`.

**This matters far beyond the install.** Every workflow step pod carries an
`argoexec` init container from `quay.io`, and that image is **66.8 MB** — about
**12 minutes at the measured rate** on a node that does not have it cached. Once
cached, later pods on that node reuse it; but a step pod that lands on a cold
node pays the whole cost again. For a loop that runs every 10 minutes that is the
difference between a working remediator and a stalled one.

**How this is handled here: the step pods are pinned to one node.**

`workflowtemplate-ops.yaml` and `cronworkflow-reconcile.yaml` both carry:

```yaml
nodeSelector:
  kubernetes.io/hostname: ka6g-dev-wk01
```

so `argoexec` is pulled once, not once per node. The value is duplicated in both
files deliberately: whether a `nodeSelector` from a referenced WorkflowTemplate
is merged into the Workflow the cron creates is not something to bet on, and the
failure is silent — the pods simply land anywhere.

`ka6g-dev-wk01` was chosen because it already runs the Argo control plane and is
the only node with an argoproj image cached. It is deliberately **not**:

| Not | Why |
| --- | --- |
| `wk05` | the RAN node — the gNB uses CPU pinning and SR-IOV; keep it quiet |
| `wk00` | already pinned to the privileged Mininet pod |
| `wk02`, `wk04` | tainted `node.kubernetes.io/unreachable` |
| `wk07` | tainted `dedicated` |
| `cp00` | control-plane taint |

Remember that **`nodeSelector` does not override taints**. If this node ever
picks one up, the step pods stay `Pending`, and `./scripts/preflight.sh` is what
reports it — it checks that the pinned node exists, is `Ready`, is untainted,
and has the images cached.

To move the pin, edit **both** files. If the quay.io link stays slow, the better
long-term fix is to mirror `argocli`, `workflow-controller` and `argoexec` into
`10.10.61.41:32000` and point `images.registry`/`images.tag` and
`executor.image.registry` in `argo/values.yaml` at it — that removes the
dependency for good, at the cost of one more slow download.

### The four rails

| Rail | Current setting | What it prevents |
| --- | --- | --- |
| `dryRun` | `"false"` for the CronWorkflow; `"true"` for the template/script defaults | Enables fixes only for explicitly supported gates. |
| in-cluster/`ALLOW_LOCAL_APPLY` interlock | on | A `DRY_RUN=false` from a workstation with the wrong kubeconfig context. |
| `MIN_RESTART_INTERVAL` (300 s) | on | Simultaneous flapping of one target. |
| `MAX_ATTEMPTS`/`ATTEMPT_WINDOW` (3 per hour) | on | The **slow** loop: a fault no restart can fix would otherwise be restarted every cooldown, forever. |

The attempt budget is the one worth understanding. It is stored on the resource
itself:

```
ka6g-testbed/restart-budget: "<first-attempt-epoch> <count> <fault-signature>"
```

so it needs no extra RBAC and cannot drift from the thing it describes. After 3
attempts within an hour, the remediator refuses and exits **3 = needs a human**
rather than restarting again. It is written *before* the restart, so a restart
that hangs still counts. The window resets the budget by itself, so a fault that
recurs next week starts clean.

The third field is the gate verdict that caused the attempt. **A different
fault starts a fresh budget**: without it, a target that exhausted 3/3 on one
problem stays blocked for the whole hour even after the problem changes. That
is how the KPM xApp ended up stuck at 3/3 for an InfluxDB outage it did not
own (2026-10-24), which required a human to run `--reset-budget`. An annotation
written by an older version (no third field) is adopted without spending a
restart, so the upgrade unblocks by itself.

A manual reset is still available after fixing an underlying cause:

```bash
./remediate.sh --reset-budget ran:deploy:ocudu-gnb
```

### Acting and checking are one loop

Acting without verifying is how a "recovery" becomes a flap loop. In Argo the
`wait`/`assert-healthy` steps close that loop; for cron or manual use the same
thing is one command:

```bash
./remediate.sh --auto --verify
#   --auto   : determine the verdict from live state, act on the first failure
#   --verify : re-derive it afterwards and report before/after
```

Exit codes: `0` resolved or nothing to do, `1` a restart failed, `3` needs a
human (no automated action for that gate, or the budget is spent).

### Which gates may act, and which will not

| Gate | Action | Why |
| --- | --- | --- |
| `gate:gnb-n2`, `gate:gnb-e2` | restart the gNB | Leaf: nobody caches its state. |
| `gate:ru` | **never** (no fix/settle step runs) | The DU/CU-CP/CU-UP are healthy; the O-RU is not delivering uplink User-Plane (OFH missing messages, typically local linuxptp/RU PTP sync lost). Restarting the gNB cannot fix the radio. |
| `gate:ptp`, `gate:ptp-deps` | **never** (report-only) | Host linuxptp is missing/unlocked or the linuxptp namespace RBAC is unreadable. Restarting the gNB/DU/CU cannot lock the node clock. |
| `gate:core-n2` | restart AMF, UPF, **then** the gNB | Restarting the AMF drops NGAP, so the gNB must redo NG setup. |
| `gate:core-sbi` | restart SMF, **then** AMF | Every NF gets a new pod IP when it is recreated, so whoever discovered it must be restarted after it (`run` waits for each rollout). The SMF is restarted too because the failure only proves the pointer, not which half moved. |
| `gate:core-pfcp` | restart UPF, SMF, **then** AMF | Same defect one hop earlier: the SMF caches the UPF's pod IP, and a restarted SMF hands the AMF a new address of its own — hence the full chain, in dependency order. |
| `gate:e2mgr`, `gate:sdl` | restart RIC owner, then the gNB | See `state-ownership.md` — the RIC forgot the node, the gNB has not. |
| `gate:xapp-sub`, `gate:xapp-health` | restart the xApp | Leaf. |
| `skipped` (young xApp) | **never** | The pod is younger than `XAPP_HEALTH_MIN_AGE`; an empty health window measures its age, not its health. Restarting it would reset the very clock being measured, so an acting loop could restart a healthy xApp once per pass until its budget ran out. |
| `gate:ccc`, `gate:ccc-control` | restart the CCC xApp | Leaf. The only CCC verdicts the workflow lets reach `fix-ccc`/`settle-ccc`. |
| `gate:ccc-ack`, `gate:ccc-failure`, `gate:ccc-discovery`, `gate:ccc-deps` | **never** (no fix/settle step runs) | Report-only: the request left the xApp, or the pod/function is not deployed. A restart cannot change the answer, so the settle loop would only burn 4 minutes and leave a red step. |
| `gate:influx-write` | restart `database/influxdb2` | The storage engine owns the wedged write path; replaying the WAL clears it. |
| `gate:xapp-influx` | restart the xApp | Only reached when the InfluxDB gate is **healthy** (it is evaluated first), i.e. a wedged client connection rather than a DB fault. |
| `gate:influx-deps` | **never** | The DB is not deployed/ready — a deployment problem, not a hang. |
| `gate:gnb-crash`, `gate:o1-adapter` | **never** | A restart cannot fix a bad argument or a config mismatch; it would flap. |
| `gate:deps` | **never** | Nothing is running — a deployment problem, not a hang. |
| `gate:mininet-*` | **never (yet)** | The topology is rebuilt from a `hostPath` tree at pod start; a blind restart may hurt. Promote `gate:mininet-path` first, after watching it fix things more than once. |
| `unknown`, `skipped` | **never** | Not a verdict to act on. |

### Going live, in order

1. `./scripts/preflight.sh --smoke` — must exit 0. Plain `preflight.sh` cannot see a gate that answers differently inside a step pod.
2. Confirm the intended mode with `./scripts/preflight.sh`; it reports whether the installed CronWorkflow is in report-only or acting mode.
3. In acting mode, `ka6g-reconcile` checks every 10 minutes and performs the ordered restart actions for supported gates. Review each Workflow's gate verdicts and remediation logs; `assert-healthy` fails the Workflow if recovery did not succeed.
4. If the loop should only report, set `dryRun: "true"` in `argo/cronworkflow-reconcile.yaml` and apply it. Change it to `"false"` only when automatic restarts are intended.

## Rollout plan

The initial report-only validation is complete. **Status 2026-10-13:** Argo,
the `ka6g-ops` WorkflowTemplate and the `ka6g-reconcile` CronWorkflow are
installed in namespace `argo`. The CronWorkflow is configured for every 10
minutes with `dryRun: "false"`; its first scheduled run was observed starting
at 15:20 UTC. This enables automated restarts for supported gates, subject to
the cooldown and per-target attempt budget above. It does not automatically
repair every failure.

## Limitations — read before trusting this

### The O1 adapter and the crash gates

> **Updated 2026-10-13:** the O1-enabled OCUDU deployment has three containers
> in the gNB pod: `ocudu-gnb`, `ocudu-o1-adapter` and `netconf-server`.
> Container-state checks inspect all of them; gNB log and SCTP probes explicitly
> exec into `ocudu-gnb`.

The adapter supplies the gNB config, so its health and the gNB's health are
related but distinct. The crash gates identify which container is failing;
neither startup/configuration failure gate triggers automatic remediation.

The gates therefore separate them deliberately: `gate:o1-adapter` (a sidecar
will not start) is reported apart from `gate:gnb-crash` (the gNB itself will not
start), and **neither is ever auto-remediated**, because a restart cannot fix a
bad argument or a config mismatch — it just flaps.

Container state is read from the kubelet (current fatal waiting reason, or
`OOMKilled` while the container is not ready), not from its cumulative restart
count. A ready container remains eligible to pass the live N2/E2 checks no
matter how many times it restarted in the past. Startup log signatures are
considered only while the current gNB container is not ready, so old failures
cannot keep a recovered gNB unhealthy. A crash-looping container's log tail is
an unstable signal — depending on when you look, the offending line may already
have scrolled away — which previously made the verdict flicker between
`gate:gnb-crash` and the auto-remediated `gate:gnb-n2`. That flicker would have
meant periodically bouncing a container that dies on startup every time.

The `CronWorkflow` remains opt-in (`install.sh` does not create it unless
`INSTALL_CRON=true`). The reusable WorkflowTemplate defaults to
`dryRun: "true"`, while the active CronWorkflow manifest overrides it to
`"false"` so it can restart targets for supported gates. Set the override to
`"true"` to pause automatic writes without uninstalling the schedule.

### The gNB gate is enabled and validated (2026-09-18)

The Argo Workflow **does** run the gNB/core steps now:

```yaml
- name: gnbGate
  value: "true"      # in argo/workflowtemplate-ops.yaml
```

It was switched on only after the gate was validated against a healthy testbed
by hand:

```
core      healthy
gnb       healthy
ric       healthy
mininet   skipped
xapp      healthy
```

Three things had to change first, and all three were bugs that made the gate
report *wrongly*, not merely imprecisely:

1. **The E2 pattern was inverted.** It could not match the real accepted-setup
   line (`E2 Setup procedure successful.`) and *did* match the weak SCTP line
   (`E2: Connection to Near-RT-RIC on <ip>:36421 established`). Enabling it
   unchanged would have called E2 healthy on SCTP alone — the exact confusion
   this repository exists to prevent.
2. **The fail pattern matched healthy noise.** `timed out` hit UE-level
   `"RRC Setup Procedure" timed out` warnings, and `E2.*failed` hit
   `[E2SM-KPM] [E] Failed to pack RIC Indication Message`. Both are routine on a
   healthy gNB. Because the verdict is "most recent event wins", a line-5833 RRC
   timeout beat the line-150 N2 success and reported a healthy gNB as `fail` —
   which, with the gate enabled, would have restarted it on every loop.
3. **N2/E2 liveness no longer comes from the log at all** — see "The gNB logs to
   a file" below. The gate reads the kernel's SCTP table instead.

`gate:gnb-crash` and `gate:o1-adapter` remain **never auto-remediated**: a
restart cannot fix a bad argument or a config mismatch, it just flaps.

The gNB gate is also still valuable standalone, as a diagnosis:

```bash
./scripts/verify-gnb.sh        # verdict on stdout, detail on stderr, no side effects
```

### The gNB logs to a file, not to stdout (and the file is huge)

The OCUDU container config sets:

```yaml
log:
  filename: /var/log/ocudu/gnb.log
metrics:
  autostart_stdout_metrics: true
```

so **`kubectl logs` on the gNB returns only the periodic metrics table** — there
is no N2 or E2 text in it at all. Every check that read the pod's stdout was
reading the wrong stream and could never pass. The gate reads the file via
`kubectl exec` into the `ocudu-gnb` container explicitly. The OCUDU pod also
contains the `ocudu-o1-adapter` and `netconf-server` containers; the gNB log
and SCTP probes must target the process container rather than rely on
Kubernetes' default-container selection.

That file reached **~74 GB in about 24 h**, flooded by
`[OFH] missed incoming User-Plane uplink messages` warnings (one per symbol). It
cannot be read whole, and a bounded head+tail cannot see its middle — which is
exactly why N2/E2 *liveness* is taken from the SCTP table rather than from log
scraping:

```
`- ESTAB 0 0  10.233.64.125%n2:58513   172.21.6.94:38412     <- N2 to the AMF
`- ESTAB 0 0  10.233.64.125%eth0:51796 10.233.21.173:36421  <- E2 to e2term
```

`GNB_N2_PEER_PORT` / `GNB_E2_PEER_PORT` default to those ports and are
overridable. The log is still used for *corroboration* (the accepted-setup line
and crash evidence) and is read as a bounded head+tail, cached once per run.

**This log volume is an operational risk, not just an annoyance** — at ~74 GB/day
it will fill the node's disk. `PRESERVE_OLD_LOGS=false` is already set, so the
real fix belongs in the OCUDU chart: cap `log.file_max_size`, or suppress the
OFH warnings. That is a change to `ran-helm-charts/`, not to `ops/`.

### Other gaps

These are real gaps, all deliberate for an initial version:

1. **The RIC API paths and the gNB log strings are verified — on THIS testbed.**
   `E2MGR_API_PATH`, the `GNB_*_REGEX` patterns and the SCTP peer ports were
   re-derived from the live cluster on 2026-09-18. They are correct for these
   images; an image or version change can invalidate them. Re-run
   `verify-all.sh` (and `PROBE=1 ./scripts/verify-ric.sh`) after any upgrade.
   `SUBMGR_API_PATH` stays unconfirmed and deliberately unused — the SDL is the
   authoritative signal, not submgr's REST port.
2. **RIC Service/deployment names are release-name dependent** (e.g.
   `r3-e2mgr` vs `ricplt-e2mgr`). The scripts discover them by substring
   (`kubectl -n ricplt get svc | grep e2mgr`) and accept `E2MGR_URL` /
   `SUBMGR_URL` overrides. Confirm the discovery works on your install.
3. **No artifact store.** Data travels through step outputs; large log dumps stay
   in the step pod logs. Nothing is archived.
4. **Deployment is not orchestrated.** This supervises a running testbed. Ordered
   bring-up via the same templates is a natural next step, not done here.
5. **No SPDX headers yet.** The repo is Apache-2.0 (see `LICENSE`), but source
   files do not carry `SPDX-License-Identifier` headers.
