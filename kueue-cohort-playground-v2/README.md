# Kueue Cohort Playground v2

A KinD-based proof of concept for exposing Kueue quota context to a
namespace-scoped user without an extra LocalQueue-info exporter.

The lab targets upstream Kueue `v0.19.16`, the release line used by RHBoK 1.5.
It deliberately uses CPU quota initially. Mokka/DRA/MIG is a later optional
scenario, after the CML and recording-rule path is proven stable.

## Hypothesis

Kueue CustomMetricLabels (CML) can carry an administrator-owned copy of a
LocalQueue's ClusterQueue reference into a native LocalQueue metric. A
recording rule can then join that mapping to ClusterQueue quota metrics and
copy the LocalQueue's project namespace into the resulting series. The result
is therefore suitable for namespace-isolated monitoring proxies.

```mermaid
flowchart LR
  LQ["LocalQueue in project-a\nnamespace: project-a\nlabel: cluster-queue=team-a"]
  CML["Kueue CML\ncustom_cluster_queue_ref=team-a"]
  LQM["kueue_local_queue_status\nnamespace: project-a"]
  CQ["ClusterQueue metrics\ncluster_queue: team-a"]
  RR["Prometheus recording rules"]
  OUT["kueue:namespace_*\nnamespace: project-a"]

  LQ --> CML --> LQM --> RR
  CQ --> RR --> OUT
```

The local queue label is intentionally a duplicate of
`LocalQueue.spec.clusterQueue`. This POC does not automate or enforce that
invariant. In a product implementation, queue resources and this label must be
administrator-owned, with admission or reconciliation enforcing equality.

## What v2 proves

1. Kueue `v0.19.16` accepts and emits CML labels when `CustomMetricLabels` is
   enabled.
2. `kueue_local_queue_status` carries CML's
   `custom_cluster_queue_ref` and preserves its source project namespace as
   `exported_namespace` under ordinary Prometheus scraping.
3. The user-facing rules inline that CML-derived identity, without a custom
   exporter, a hard-coded queue list, or an intermediate mapping metric.
4. Guaranteed quota, resource usage, and conservative Cohort borrowable quota
   are projected as `kueue:namespace_*` series bearing the project namespace.

The KinD Prometheus endpoint does not implement OpenShift's
`prom-label-proxy`. The proof checks the essential prerequisite: the resulting
series have the project namespace label that such a proxy selects. A later
OpenShift/RHOAI validation must exercise the proxy itself.

## Prerequisites

- Docker Desktop or Podman
- KinD v0.20+
- Helm v3+
- kubectl
- curl and Python 3 (validation script)

## Run

```bash
./setup.sh

# In another terminal, if NodePort access is unavailable:
kubectl port-forward -n monitoring svc/kube-prom-stack-kube-prome-prometheus 9090:9090

./validate-metrics.sh
./generate-workloads.sh normal
./generate-workloads.sh borrowing
./generate-workloads.sh exhaustion
./generate-workloads.sh status
```

Use `./teardown.sh` to remove only the `kueue-cohort-playground-v2` KinD
cluster.

## Example queries: reading the demo as a data scientist

This section explains the outcome of the demo without requiring familiarity
with Kueue, Prometheus, or the recording-rule implementation.

The examples use the ML team's project, `kueue-playground-ml`, and CPU. CPU
values are expressed in cores: `1` means one CPU core and `0.25` means 250
millicores. Run the queries in the Prometheus expression browser at
`http://localhost:9090/graph`, or use the port-forward command in the run
instructions if that address is not available.

The values below are from the freshly created demo before a workload is
running. They change as workloads start and finish, and as other queues use or
release shared Cohort capacity.

### 1. What is my team's guaranteed allocation?

```promql
kueue:namespace_guaranteed_quota{
  namespace="kueue-playground-ml",
  resource="cpu"
}
```

Expected demo result:

```text
namespace="kueue-playground-ml", cluster_queue="team-ml"  1
```

This means the ML team has one CPU core that is reserved for it. Kueue can
admit work within this amount regardless of whether sibling teams are busy.
This is the stable, contractual answer to “what am I entitled to?”

### 2. How much CPU am I using right now?

```promql
kueue:namespace_resource_usage{
  namespace="kueue-playground-ml",
  resource="cpu"
}
```

Expected result while the demo is idle:

```text
namespace="kueue-playground-ml", cluster_queue="team-ml"  0
```

This is Kueue's queue-accounted usage, not host-level CPU utilization. It
answers “how much quota does my admitted work currently consume?” Run one of
the workload scenarios and repeat the query while its Jobs are admitted to see
a nonzero value. Once those Jobs finish, the value returns to zero.

### 3. How much more can I borrow at this moment?

```promql
kueue:namespace_borrowable_quota{
  namespace="kueue-playground-ml",
  resource="cpu"
}
```

Expected idle-demo result:

```text
namespace="kueue-playground-ml", cluster_queue="team-ml"  1.5
```

This is capacity that the ML team may borrow from its Cohort, subject to its
configured borrowing limit and current shared capacity. Unlike guaranteed
quota, it is opportunistic: it can decrease when another team needs capacity.
The value is deliberately conservative. A positive value means that at least
this much capacity is safely available; zero does not prove Kueue would reject
the next workload.

### 4. What is my effective ceiling right now?

```promql
kueue:namespace_guaranteed_quota{
  namespace="kueue-playground-ml",
  resource="cpu"
}
+
kueue:namespace_borrowable_quota{
  namespace="kueue-playground-ml",
  resource="cpu"
}
```

Expected idle-demo result: `1 + 1.5 = 2.5` CPU cores.

This is the best current answer to “how large could my admitted workload set
be?” The first CPU core is guaranteed; the additional 1.5 cores are borrowed
capacity and should not be treated as a permanent allocation.

### 5. How much headroom remains before work is likely to queue?

```promql
kueue:namespace_guaranteed_quota{
  namespace="kueue-playground-ml",
  resource="cpu"
}
+
kueue:namespace_borrowable_quota{
  namespace="kueue-playground-ml",
  resource="cpu"
-
kueue:namespace_resource_usage{
  namespace="kueue-playground-ml",
  resource="cpu"
}
```

Expected idle-demo result: `2.5` CPU cores. If admitted ML workloads consume
`1.25` cores, this query returns approximately `1.25` cores of remaining
headroom. A negative result means current usage exceeds the conservatively
reported ceiling; it does not necessarily mean Kueue has made an error, since
borrowable capacity can shrink after workloads were admitted.

### Why these queries matter

Without this demo's CML and projection rules, a non-admin user can often see
that their workload is pending but cannot read the ClusterQueue and Cohort data
that explains why. These queries turn that opaque state into four practical
answers:

| User question | Query | What it tells them |
| --- | --- | --- |
| What am I guaranteed? | Guaranteed quota | The team's dedicated allocation. |
| What am I consuming? | Resource usage | The quota currently held by admitted work. |
| What extra capacity exists now? | Borrowable quota | A conservative view of shared capacity currently available. |
| Why might new work queue? | Headroom | The gap between the current ceiling and current usage. |

## CML configuration

`manifests/kueue-values.yaml` enables the upstream alpha feature gate and
configures this label promotion:

```yaml
metrics:
  customLabels:
    - name: cluster_queue_ref
      sourceKind: LocalQueue
      sourceLabelKey: rhoai.opendatahub.io/cluster-queue
```

Each lab LocalQueue has a matching label, for example:

```yaml
metadata:
  labels:
    rhoai.opendatahub.io/cluster-queue: team-ml
spec:
  clusterQueue: team-ml
```

Kueue exposes the promoted value as `custom_cluster_queue_ref`. With ordinary
Prometheus scraping, the source LocalQueue namespace is preserved as
`exported_namespace` because the Kueue scrape target already has
`namespace=kueue-system`. Each user-facing projection rule uses
`label_replace` to copy that trusted source value into `namespace` and add the
native `cluster_queue` label before it joins against Kueue's ClusterQueue and
Cohort metrics.

### Preserving the LocalQueue namespace

This detail is essential to the proof. Kueue's LocalQueue metric endpoint
emits the namespace of the LocalQueue object, while Prometheus service
discovery also supplies the namespace of the scrape target:

```text
# Kueue emits this for a LocalQueue.
namespace="project-a"

# The controller Service being scraped is in this namespace.
namespace="kueue-system"
```

Those labels collide. With Prometheus's default `honorLabels: false`, the
target label wins and the metric's value is retained as:

```text
namespace="kueue-system"
exported_namespace="project-a"
```

There are two valid ways to make the project namespace available to the
recording rules:

| Strategy | Behavior | Trade-off |
| --- | --- | --- |
| Set `honorLabels: true` on the Kueue ServiceMonitor | Prometheus preserves Kueue's `namespace="project-a"` label and drops the conflicting target namespace. | Simple rule expressions, but changes label-precedence behavior for every metric from that scrape target. Retain a separate target-provenance label if it is needed operationally. |
| Leave the default behavior and use `exported_namespace` | Prometheus keeps the target `namespace="kueue-system"`; the recording rule copies `exported_namespace` to the derived metric's `namespace`. | Makes the transformation explicit and keeps ordinary scrape behavior. The rule must intentionally promote only a label produced by the trusted Kueue controller. |

V2 uses the second strategy. Each user-facing projection rule reads
`exported_namespace` from Kueue's native LocalQueue status metric and writes
the project namespace only onto its derived output. Raw Kueue metrics remain
unchanged. The resulting user-facing metrics carry `namespace="project-a"`,
which is the label an OpenShift namespace proxy can select.

## Why the recording rules exist

Recording rules are not merely a dashboard-performance optimization in this
design. Kueue's raw ClusterQueue and Cohort metrics remain cluster-scoped and
are scraped from `kueue-system`. A non-elevated user behind a namespace proxy
cannot query them, even if they know the CML label value to filter on. The
rules run inside Prometheus, where both the raw ClusterQueue data and the
LocalQueue-derived project mapping are available, and materialize new series
with the project namespace label.

That server-side materialization is required for the standard end-user
monitoring path. It does not specifically have to be implemented as Prometheus
recording rules: a trusted metrics transformer, a purpose-built API, or a
different privileged projection service could perform the same function.
Recording rules are the smallest deployment footprint for this POC because
they add no new process or Kubernetes API reader.

| Rule or calculation | Required for a project-scoped monitoring query? | Why |
| --- | --- | --- |
| CML-derived LocalQueue expression | Yes, conceptually | Converts the native LocalQueue metric plus CML label into the project-to-ClusterQueue identity used by every projection. V2 inlines it rather than recording a separate mapping metric. |
| `kueue:namespace_guaranteed_quota` | Yes, conceptually | Projects the otherwise invisible ClusterQueue `nominalQuota` into the project namespace. |
| `kueue:namespace_resource_usage` | Yes, conceptually | Projects ClusterQueue usage so the numerator and denominator have the same namespace-scoped label set. |
| `kueue:namespace_borrowable_quota` | Yes, if the product presents dynamic/effective capacity | Projects the Cohort-derived, conservative borrowing floor. It is not required for a guaranteed-quota-only experience. |
| `kueue:cq_cohort_available` | No | An intermediate helper for the borrowable calculation. It avoids repeating a complex expression and makes rule evaluation and debugging cheaper; it can be inlined if necessary. |
| Effective ceiling, remaining guaranteed quota, headroom, utilization ratio | No | These are arithmetic over already-project-scoped output metrics. A dashboard can calculate them at query time. Record them only if they are heavily reused or their evaluation cost warrants it. |

### Consequences of using recording rules

- They are evaluated by the privileged Prometheus instance, not by the
  namespace-scoped user. This is what bridges the visibility boundary.
- Outputs update on the rule interval. The lab uses 15 seconds for usage and
  30 seconds for quota and borrowing calculations; values are not a
  transactionally exact snapshot of Kueue admission.
- They intentionally disclose derived information. RBAC still prevents users
  from reading ClusterQueue or Cohort objects, but the projected values are a
  policy decision and must expose only the requesting project's allocation.
- The mapping must be one-to-one enough for the intended view. Multiple
  LocalQueues or ClusterQueues in one project produce multiple series; a UI
  must choose whether to show each queue or explicitly aggregate them.

## Output metrics

| Metric | Meaning |
| --- | --- |
| `kueue:namespace_guaranteed_quota` | Exact ClusterQueue nominal quota projected to a project namespace |
| `kueue:namespace_resource_usage` | ClusterQueue resource usage projected to a project namespace |
| `kueue:namespace_borrowable_quota` | Conservative current Cohort capacity, capped by borrowing limit |

The borrowable figure remains a pessimistic floor: Kueue's
`subtree_reservations` includes guaranteed consumption as well as borrowed
consumption. A positive result is safe; zero is not proof that Kueue would
reject further work.

## Layout

```text
manifests/
  kueue-values.yaml          # v0.19 CML feature/configuration
  topology-hierarchical.yaml # Cohort hierarchy and labelled LocalQueues
  topology-flat.yaml         # Flat Cohort topology and labelled LocalQueues
  recording-rules.yaml       # CML-based namespace projection
setup.sh                     # creates the v2 KinD cluster
validate-metrics.sh          # validates native CML and projected metrics
```

## Deferred work

- Enforce `metadata.labels[cluster-queue] == spec.clusterQueue`.
- Validate the output through OpenShift Thanos prom-label-proxy as a
  non-elevated project user.
- Add a Mokka profile for synthetic GPUs/MIG, DRA ResourceClaims, and DCGM
  telemetry after the core path is stable.
