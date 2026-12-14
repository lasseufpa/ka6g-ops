# State ownership and the restart rule

The ordering of restarts in this testbed is not a convention. It falls out of
**which component owns which piece of state, and who caches it**.

> **The restart order is the inverse of the state-ownership order.**
>
> Restarting a component that *owns* state invalidates every component that
> *caches* that state. So restarting an owner implies restarting its cachers —
> and the cachers must go **after** the owner, so they re-read the fresh state.

## The table

| Component | Owns this state | Caches state from | Restarting it invalidates |
| --- | --- | --- | --- |
| `tp-net/onos`, `tp-net/mininet` | transport topology, OVS flows | — | gNB and core reachability |
| `core/open5gs` (AMF, UPF, …) | UE context, NGAP/GTP-U sessions, N2/N3 reachability | — | gNB N2 attach, UE sessions |
| `ricplt-e2term` | **SCTP associations to E2 nodes** | — | every connected E2 node is dropped at the RIC |
| `ricplt-e2mgr` | **the E2 node registry** (in-memory) | `e2term` (via RMR) | the node list seen by `submgr`, `rtmgr` |
| `ricplt-dbaas` (SDL/Redis) | **the SDL** — where the xApp reads E2 node state | `e2mgr` writes into it | every xApp reading the SDL |
| `ricplt-submgr` | E2 subscriptions | `e2mgr` / SDL | xApp subscriptions |
| `ran/ocudu-gnb` | its N2/E2 associations, radio state | core (N2), RIC (E2) | — (leaf) |
| `database/influxdb2` | **the KPM metric store** — its WAL and TSM shards / write path | — | nothing reads it back into the RAN path, but the xApp's long-lived write client holds its connections |
| `ricxapp/hw-python` (KPM) | its subscription bookkeeping | SDL, **InfluxDB (write target)** | — (leaf) |
| `ricxapp/ccc-python` (CCC) | its slice-ratio bookkeeping and pending control requests | SDL (E2 node list), KPM metrics | — (leaf) |

Leaves are `ocudu-gnb` and both xApps: nothing caches *their* state, so
restarting a leaf never cascades.

## The one piece of state nobody owns: a pod IP

Every Open5GS NF is addressed by its **pod IP**, and a pod IP is re-issued on
every recreation. Consumer NFs cache the address they discovered, so a rollout
silently invalidates every peer that already knows the old one — no pod changes
phase, nothing crashes, and the failure only appears when the next session is
attempted (2026-12-09: the SMF was recreated, the AMF dialled the old address for
17 h, and every UE got `payload was not forwarded` while all gates were green).

The chain is `UPF -> SMF -> AMF`: each caches the one before it, so the restart
order is the same as the discovery order — **UPF, then SMF, then AMF**. That is
what `gate:core-pfcp` (the first hop went stale) and `gate:core-sbi` (the second
did) encode, and it is why neither may be reordered. Detection lives in
`lib.sh::amf_sbi_stale` / `smf_pfcp_stale`: an address named in a connect
failure that no pod holds any more, while the peer itself is alive, is a stale
pointer and nothing else.

The two xApps are not peers, though. CCC is **downstream of KPM**: KPM is its
data source in dynamic mode and the evidence that the E2 node is registered in
either mode. That is why `verify-ccc-xapp.sh` runs the KPM gate first and
answers `skipped` rather than blaming CCC, and why the workflow places its
steps after the KPM ones.

## The chain, and where it breaks

```
gNB --SCTP 36422--> e2term --RMR rte|1080--> e2mgr --SDL write--> dbaas
                                                                   │
                              xApp <-- sdlGetNodeBList (CONNECTED) ─┘
                                └-- POST /ric/v1/subscriptions --> submgr
```

Each hop fails independently. In particular the RMR routes live in **ConfigMap
data** (`rte|1080|e2mgr.rmr.ricplt:4561` in `ric-dep/helm/e2mgr/templates/configmap.yaml`),
so a stale ConfigMap plus a restarted pod yields a broken internal path with
**every probe green**.

### The scenario this repo exists for

The gNB logs "E2 connected" (SCTP up, E2 Setup Request sent) while the RIC has
not registered the node, because `e2term` → `e2mgr`, or `e2mgr` → SDL, is
broken. The xApp's reconciliation loop polls `sdlGetNodeBList()` every 30 s,
finds nothing, and silently subscribes to nothing.

Sequencing that fixes it:

```
1. fix the RIC internals
2. restart the gNB          ← the RIC forgot it; its cached belief is stale
3. verify the RIC sees it
4. only then start the xApp
```

## Disagreement matrix

Checked in order; the **first failing gate** determines the action.
(`1` = gNB, `2` = e2mgr, `3` = SDL, `4` = submgr.)

| 1 gNB | 2 e2mgr | 3 SDL | 4 submgr | Verdict → action |
| --- | --- | --- | --- | --- |
| ✅ | ❌ | — | — | `gate:e2mgr` → restart `e2term`, `e2mgr`, **then gNB** |
| ✅ | ✅ | ❌ | — | `gate:sdl` → restart `dbaas`, `e2mgr`, **then gNB** |
| ✅ | ✅ | ✅ | ❌ | `gate:submgr` → restart `submgr`, then xApp |
| ✅ | ✅ | ✅ | ✅ | `gate:xapp*` → restart the xApp only |
| ❌ | — | — | — | `gate:gnb-*` / `gate:core-*` → gNB or core; **do not touch the RIC** |
| pod absent | — | — | — | `gate:deps` → report only, never auto-remediate |

`gate:ru` is a radio-path verdict, not a gNB restart verdict: the DU/CU-CP/CU-UP
are healthy (F1-C/E2 associated), but the DU is missing uplink User-Plane samples
from the O-RU (`Sector#0: missed incoming User-Plane uplink messages`). First
check the gNB node's local linuxptp pod (`verify-ptp.sh` / `kubectl -n linuxptp
get pods`): an unlocked host clock makes the O-RU lose sync without any gNB
fault. If host PTP is healthy, check `show oru-status` / `show sync-trace` on
the RU (expect `Sync State: SYNCHRONIZED`). The O-RU is external, so
`remediate.sh` reports it as needs-a-human and never restarts the DU/CU. The
same rule applies to `gate:ptp`: report-only, never restart the gNB.

`gate:ccc*` sits one hop further down the same chain: CCC is a leaf like KPM, so
`gate:ccc` / `gate:ccc-control` restart only the CCC Deployment. The remaining
CCC verdicts (`discovery`, `ack`, `failure`) mean the request left the xApp and
the *gNB* did not honour it — restarting CCC cannot change that answer, so they
are reported, not acted on. Because the CCC gate defers to KPM, a CCC verdict is
never the first failing gate in a run. The workflow encodes this: only
`gate:ccc` and `gate:ccc-control` are allowed to start `fix-ccc`/`settle-ccc`.

### `gate:ccc-ack` needs two witnesses

The ACK is not owned by CCC alone. `rtmgr`'s `generateXappRoutes()` adds a
12041/12042 route for **every** non-platform xApp, so RMR may deliver the
`RICcontrolAcknowledge` to a different xApp (observed: the KPM xApp handled
msg type 12041 while CCC saw nothing). A missing ACK at CCC is therefore only
a fault if the **gNB** also did not acknowledge: the gate falls back to the
gNB's `Sending E2 RIC Control Acknowledge` log line over a bounded, timestamped
tail. This keeps a platform routing artefact from being reported as a CCC
fault — and from being restarted, which could never fix it.

### The metric path is a second chain

```
gNB --E2/KPM--> e2term --RMR--> xApp --HTTP /api/v2/write--> database/influxdb2
```

Only the last hop is judged by `verify-influx.sh`, but it is a real hop: when
the storage engine stalls (its `--storage-write-timeout` is 10 s), every write
is aborted while *every* signal on the E2 path stays green — indications are
received, decoded, and forwarded via RMR, and the xApp's own `status` can even
read `OK`. The xApp gate then reports `gate:xapp-influx` (indications progressed,
points did not land), and `remediate.sh` restarts **InfluxDB**, not the xApp.

`verify-influx.sh` is evaluated **before** `verify-xapp.sh` everywhere
(`--auto`, `assert-healthy`, `verify-all.sh`, `gate-matrix.sh`) so a DB-wide
fault is never attributed to the xApp. Reaching `gate:xapp-influx` therefore
means the DB answered normally in the same pass — a wedged client connection,
which restarting the xApp does fix.

Fail-fast on the **highest** layer first — the opposite of debugging
bottom-up from whichever log you happened to read.

## The simulated RAN

A `kind: ueransim` fleet is a **leaf** in this graph, like an xApp: it owns
nothing another gate depends on, and nothing it caches is invalidated by a RIC
restart — there is no E2 at all. What it does own is the *sessions* its UEs hold
inside the core's SMF, which is why the two cannot be judged together:

| Verdict | Action | Why |
| --- | --- | --- |
| `gate:ueransim-pod` | restart the gNB/UE StatefulSet whose replicas are unready | The pod, not the config, is what changed. Re-derived from live state, so a healthy member of the fleet is never bounced alongside a broken one. |
| `gate:ueransim-ues` | restart the UE StatefulSet | The gNB is ready (NGAP up, SCTP to the AMF), so the stale half is the UE's registration. |
| `gate:ueransim-missing` | **needs a human** | An absent release is a fact about the scenario, not a fault. A restart cannot create an object; `runner apply` can. |
| `gate:ueransim-deps` | **needs a human** | The namespace is unreadable, so nothing about the fleet is known. |

The gate runs only when the scenario deploys a fleet (`simGate`), and it is
given the fleet (`sims`) rather than discovering it: a release the config no
longer describes must not be kept alive by the loop.

## Where this is implemented

* `scripts/verify-core.sh`, `verify-ric.sh`, `verify-gnb.sh`, `verify-influx.sh`,
  `verify-xapp.sh`, `verify-ccc-xapp.sh`, `verify-ueransim.sh` — produce the gates
  above.
* `scripts/remediate.sh` — the executable form of the matrix. **This file is the
  source of truth** for the actual cascade; the table above is documentation.
  If they disagree, the script wins — fix the table.
* `scripts/preflight.sh` — checks that the stack can perform every action in the
  matrix (per-action `auth can-i` as the step ServiceAccount) before anyone flips
  `DRY_RUN`. A permission gap is invisible until it matters.

Each action is limited by a per-target attempt budget (`MAX_ATTEMPTS` restarts
within `ATTEMPT_WINDOW`, recorded on the resource itself). A restart that has
failed three times has failed for a reason a fourth will not fix, so the
remediator stops and reports `needs a human` instead of flapping.

## The transport network

The emulated transport (`mininet` + `onos-onos`) owns the *path* between the RAN
and the core: OVS flow state and the topology built at pod start.

Its gate (`verify-mininet.sh`) is deliberately conditional — it runs only when
the failure pattern points at the transport, which is "the gNB cannot attach
while its container is healthy and the core is Running". Unlike the other gates
it is never auto-remediated, because the topology is re-created from a hostPath
tree on the worker at pod start.

## Adding a component

1. Add its row here: what it owns, what it caches, who it invalidates.
2. Teach a verify script to produce a `gate:<name>` token for it.
3. Add a `case` arm in `remediate.sh` listing owner → cachers, in that order.
4. Add the gate as a step in `argo/workflowtemplate-ops.yaml` — in the parallel
   layer group if it does not depend on another layer, otherwise inside a
   sequential chain — and to the script list in its `assert-healthy` template.
