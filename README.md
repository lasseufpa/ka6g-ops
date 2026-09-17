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
│   ├── verify-mininet.sh           # gate: emulated transport (OVS + ONOS), conditional
│   ├── verify-xapp.sh              # gate: xApp process + E2 subscription
│   ├── verify-all.sh               # run every gate locally, print a summary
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
gate:core-n2     # the 5G core cannot serve the RAN
gate:e2mgr       # the gNB claims E2 ok but the RIC has no node registered
gate:sdl         # the SDL is unreachable, or e2mgr has the node but never wrote it
gate:xapp-sub    # a Running xApp has no E2 subscription recorded
gate:deps        # a required pod is not running at all — never auto-remediated

gate:mininet-mode     # gNB and core NADs disagree about the topology
gate:mininet-deps     # the mininet or ONOS pods are not running
gate:mininet-onos     # ONOS sees no switch, or a link is not ACTIVE
gate:mininet-path     # the emulated fabric is not carrying packets
gate:mininet-vantage  # a direction could not be measured (pod not exec-able)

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

# 4. One loop, now, by hand:
argo -n argo submit --from cronwf/ka6g-reconcile --watch
```

Refreshing the scripts needs no image rebuild — the ConfigMap is re-read by each
step pod:

```bash
kubectl -n argo create configmap ka6g-ops-scripts \
    --from-file=ops/scripts/ --dry-run=client -o yaml | kubectl apply -f -
```

Useful commands:

```bash
argo -n argo list                                       # run history
argo -n argo logs -n argo @latest check-ric             # one step's log
kubectl -n argo get pods                                # one pod per step
kubectl -n argo port-forward svc/argo-workflows-server 2746:2746   # the UI
./argo/install.sh UNINSTALL=true                        # remove ka6g objects
```

### RBAC model

The `ka6g-ops` ServiceAccount lives in `argo` and gets namespace-scoped Roles
only — `get/list/watch` on pods and logs, `patch` on deployments/statefulsets
(= `rollout restart`), and `delete` on pods. **No ClusterRole, no cluster-admin.**

`argo/values.yaml` sets `singleNamespace: true`, so the workflow controller is
scoped to `argo` with Roles instead of ClusterRoles. The step pods reach into
`tp-net` / `ricplt` / `ricxapp` using `ka6g-ops`'s per-namespace Roles; the
controller never needs those permissions.

`workflow.rbac.create: true` with `workflow.serviceAccount.name: ka6g-ops`
makes the chart add the Argo-specific `workflowtaskresults` permission to our
SA. Without it, **every step fails before running**:

```
workflowtaskresults.argoproj.io is forbidden: User
"system:serviceaccount:argo:ka6g-ops" cannot create resource "workflowtaskresults"
```

---

## The loop

`cronworkflow-reconcile.yaml` runs every 2 minutes (`concurrencyPolicy: Forbid`,
so two loops can never fight):

```
check RIC ──broken──> remediate (owner first, then cachers) ──> wait for RIC green
   │
 healthy
   └──> wait for gNB (N2 + E2) ──> wait for xApp ──> assert-healthy
```

* **`gate`** runs a verify script once. `continueOn: failed: true` so the flow
  branches instead of aborting.
* **`wait`** is the "sometimes I have to wait for it to work" mechanism: the same
  script under `retryStrategy` (12 × ~30 s). No `sleep` loops in bash.
* **`remediate`** runs `remediate.sh <gate>` — the disagreement matrix.
* **`assert-healthy`** is the only step allowed to fail the workflow. A red
  workflow therefore means **"still broken after remediation, needs a human"** —
  ignore the intermediate step colours.

### Dry-run first

`remediate.sh` **defaults to report-only**. It prints what it would restart and
touches nothing. `cronworkflow-reconcile.yaml` ships with `dryRun: "true"`.

After a few days of report-only output matching what you would have done by
hand, flip the switch **in the file** and re-apply:

```bash
# edit ops/argo/cronworkflow-reconcile.yaml -> dryRun: "false"
kubectl -n argo apply -f ops/argo/cronworkflow-reconcile.yaml
```

That is deliberately a file edit rather than a `kubectl patch`, so the change is
reviewable in Git and cannot be silently reverted by the next `install.sh`.

A middle step worth taking: enable one gate at a time. `cooldown` (default
300 s) is the rate limiter; raise it while you build confidence.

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
| `gate:mininet-vantage` | A direction **could not be measured** — see below |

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

### `gate:mininet-vantage` is a real limitation, not a bug

The `ocudu-gnb` container has no `ping`, and during the O1 work it is not always
exec-able; the `ocudu-o1-adapter` container shares the pod's network namespace and
is used as a fallback, but it crash-loops. When a direction cannot be measured
the gate says so instead of guessing:

> **A broken measurement must never be reported as packet loss.** An earlier
> revision of `pod_ping` scored a failed `kubectl exec` as a lost ping and
> reported a perfectly healthy path as broken.

In practice this means the gNB→core direction may report `vantage` while the
core→gNB direction is measured fine. Two ways to close that: add `iputils` to the
gNB image, or run a prober pod that attaches the same NADs. Both are changes to
other repos, so neither is done here.

### Nothing here is auto-remediated yet

All five transport verdicts map to *needs a human* in `remediate.sh`. The Mininet
topology is re-created from a `hostPath` tree on the worker at pod start, so a
blind restart is as likely to make things worse as better. The natural candidate
to promote first is `gate:mininet-path` → restart `mininet`, then the gNB — but
only after you have watched a restart fix it more than once.

## Rollout plan

| Week | Do |
| --- | --- |
| 1 | Run `verify-all.sh` by hand. Fix the gate regexes and API paths against the real cluster. **No Argo yet.** |
| 2 | Install Argo Workflows + RBAC. Submit one workflow with a single `gate` step. Confirm outputs and logs. |
| 3 | Turn on the `CronWorkflow` with `DRY_RUN=true`. Compare its reports to what you actually did. |
| 4 | Flip `DRY_RUN=false` for the one or two gates you have seen succeed repeatedly. Leave the rest report-only. |

## Limitations — read before trusting this

### The O1 adapter and the crash gates

The OCUDU pod runs three containers: `ocudu-gnb`, `ocudu-o1-adapter` and
`netconf-server`. With `ENABLE_OCUDU_O1=true` the adapter supplies the gNB
config, so its health and the gNB's health are related but distinct — and the
adapter crash-looping is an *expected* state while the O1 adaptation is being
developed, not a runtime fault.

The gates therefore separate them deliberately: `gate:o1-adapter` (a sidecar
will not start) is reported apart from `gate:gnb-crash` (the gNB itself will not
start), and **neither is ever auto-remediated**, because a restart cannot fix a
bad argument or a config mismatch — it just flaps.

Container state is read from the kubelet (fatal waiting reason, restart count,
`OOMKilled`), not from the log. A crash-looping container's log tail is an
unstable signal — depending on when you look, the offending line may already
have scrolled away — which previously made the verdict flicker between
`gate:gnb-crash` and the auto-remediated `gate:gnb-n2`. That flicker would have
meant periodically bouncing a container that dies on startup every time.

The practical consequence: **while O1 integration is in flux, leave the
`CronWorkflow` disabled** (`install.sh` does not create it unless
`INSTALL_CRON=true`). Run `verify-all.sh` by hand instead — it gives you the same
verdicts without a loop reporting the same expected failure every 2 minutes.

### The gNB gate is opt-in (`gnbGate=false`)

The Argo Workflow does **not** run the gNB/core steps by default:

```yaml
- name: gnbGate
  value: "false"     # in argo/workflowtemplate-ops.yaml
```

This is deliberate, and it is the honest position. A detector that drives
remediation has to be built against a **known-good baseline**; the gNB does not
have one yet. The `GNB_*` patterns in `lib.sh` were written against a build that
does not work, so enabling them would mean automating a moving target — and the
failure modes will change as soon as the adaptation lands.

Meanwhile the gNB gate is still valuable *read-only*:

```bash
./scripts/verify-gnb.sh        # full diagnosis, exit code, no side effects
```

That is exactly how the two real deployment problems were found: a VFIO
permission failure (`EAL: Cannot open /dev/vfio/171: Permission denied`) and a
config mismatch (`Maximum PUSCH and SRS concurrency (15) exceeds the number of
main pool threads (11)`), plus the discovery that the crash-looping container was
the O1 adapter rather than the gNB.

The gates that **are** enabled by default are `verify-core.sh`, `verify-ric.sh`
and `verify-xapp.sh`, whose signals were verified against the live cluster. To
turn the gNB steps on for a manual run:

```bash
argo -n argo submit --from cronwf/ka6g-reconcile -p gnbGate=true --watch
```

Then, once a known-good baseline exists: re-derive the `GNB_*` regexes from that
baseline's logs and flip the default in `workflowtemplate-ops.yaml`.

### Other gaps

These are real gaps, all deliberate for an initial version:

1. **The RIC API paths and the gNB log strings are not verified against your
   images.** `E2MGR_API_PATH`, `SUBMGR_API_PATH` and the `*_REGEX` variables in
   `lib.sh` are sane defaults, not gospel. The gates fail loudly with
   `gate:*` plus the raw response when they do not match. Run `verify-all.sh`
   and `PROBE=1` on a **healthy** testbed first and pin the values that match.
   This is the first thing to do and the only part that cannot be skipped.
2. **RIC Service/deployment names are release-name dependent** (e.g.
   `r3-e2mgr` vs `ricplt-e2mgr`). The scripts discover them by substring
   (`kubectl -n ricplt get svc | grep e2mgr`) and accept `E2MGR_URL` /
   `SUBMGR_URL` overrides. Confirm the discovery works on your install.
3. **No artifact store.** Data travels through step outputs; large log dumps stay
   in the step pod logs. Nothing is archived.
4. **Deployment is not orchestrated.** This supervises a running testbed. Ordered
   bring-up via the same templates is a natural next step, not done here.
5. **No license chosen yet.** Add `SPDX-License-Identifier` headers once the
   repo has one.
