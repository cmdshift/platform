---
name: resource-sizing
description: Setting or auditing container resources — sizing convention (lean requests, generous CPU limits, memory ≈ P99×1.2, limit 1.5×), memory_audit, cpu_audit, request_audit, vpa_recs, quota, trend reading. Runs in a subagent; the root agent dispatches it, never loads it.
---

# Resource sizing

Detail: [runbooks/local/memory-sizing-audit.md](../../../runbooks/local/memory-sizing-audit.md).

## The convention

- **Requests lean** (10-50m CPU): they are the scheduling side, not a performance knob.
- **CPU limits generous** (200m-2000m): throttling is the silent killer. One suspect: `prometheus_query 'container_cpu_cfs_throttled_periods_total{namespace="…",container="…"}'`.
- **Memory: request ≈ P99 × 1.2, limit = 1.5 × request.** Deviations record their rationale in the group README component's `### Sizing` (`writing-yaml` Comments rules: evidence numbers, no dates). Velero is the shaped deviation: request 448Mi covers the observed 387Mi burst, while the limit stays 512Mi for spike absorption (kopia maintenance OOM-killed it at 1.5×; that evidence belongs to the limit).
- **Flux delivery controllers** (source/helm) floor at 1000m CPU / 512Mi-1Gi, or they wedge the pipeline.
- **Tune internal concurrency/cadence before sizing around a burn**: openobserve's ~830m sustained CPU was bursty zstd dump/merge plus 60s compaction; thread caps 2, intervals (retention 30s, push 60s, compact 150s), and cache caps (memtable 768MB, memory-cache 512, datafusion 256, disk cache off) brought it to ~200m.
- **A memory limit below the workload's own cache budget** (a chart default taking % of mem_total) makes the OOM killer the eviction policy: cap the cache budget explicitly.
- **Hook jobs are pods**: a hook without resources is admission-denied and wedges install AND uninstall (an uninstall hook hung an HR in `uninstalling`). Size both with convention minimums (short-lived, no P99 evidence); procedure: the `adopt-chart` skill's Admission, network, runtime surfaces.
- **Quota**: every workload namespace has `ResourceQuota/compute`; a bump or replica that exceeds it wedges the rollout with `exceeded quota` (StartError/FailedCreate, not a helm error). Move bumps and quota headroom in the same change.
  - Exception-exempt containers (PolicyException, no resources) still fail quota; their only defaults source is a namespace LimitRange ([adding-a-workload.md](../../../runbooks/local/adding-a-workload.md), quota vs exception).
  - **Surge clause**: headroom must admit a rollout surge pod of the namespace's largest Deployment on requests AND limits, cpu AND memory; any one face can run out alone (evidence: `bases/datastores-config/README.md`).
  - A quota-exceeded ReplicaSet doesn't self-heal when the quota rises: annotate the stuck RS.

## The audits

- `memory_audit [pct]`: anything near its limit? Footer counts limit-less containers; 3 (control-plane statics) is expected.
- `cpu_audit [pct]`: same for CPU, plus the top-10 by % of CFS periods throttled (>5% is worth a look).
- `request_audit [pct]`: are requests honest? ≥100% of memory request = first evicted under node pressure.
- `vpa_recs [ns]`: what the Off-mode VPAs recommend (P99-shaped). A rec is a candidate request, not a drop-in: cross-check it against the usage audits and the convention. VPAs are hand-maintained per workload in the group manifest (`manifests/bases/autoscaling/README.md`).
- **Seasoning gate**: recs <48h after a rebuild are ramp-polluted (one came back +530% CPU that never materialized), and outage crashloops skew them (cloudnative-pg 75→105Mi). Distrust recs whose window overlaps either; cross-check every delta against the 7d max/P99.
- **Below ~20Mi, reject over-conservative recs** (22Mi rec vs 13Mi P99 under a 16Mi request): the trend wins.

## Querying O2

- `cpu_audit`'s throttle check rides `prometheus_query`; `memory_audit` uses `kubectl top --containers` (no O2 dependency).
- **Labels**: metric-defined ones survive; `job` → `service_name`, `instance` → `service_instance_id`.
- **Memory gauges** are kubeletstats: `k8s_pod_memory_working_set`/`k8s_pod_memory_rss` (pod) and `container_memory_working_set` (adds `k8s_container_name`), with OTel labels (`k8s_namespace_name`/`k8s_pod_name`/`k8s_node_name`). The gateway's cadvisor scrape keeps only `container_fs_*` + `container_cpu_cfs_*`, so there is no `container_memory_working_set_bytes`.
- **Sizing P99** (instant, no `-r`): `max_over_time(container_memory_working_set{k8s_namespace_name="<ns>"}[7d])`. Some series lack `k8s_container_name` (velero server): sanity-check a selector against `kubectl top`.
- **Range mode under-samples bursts** (~30 points over 7d): for burst evidence use instant `max_over_time`/`quantile_over_time` over `[7d]` plus `kubectl top`.
- **Gap clusters in 7d trends are environment outages** (host sleep, dead store companion), never query faults: check `pmset -g log` and `docker ps` before the store. Instant queries look clean through anything.

## Interpretation

- **Trend, not snapshot**: a fresh cluster's first ~3h is a ramp.
- **Shapes**: steady climb = leak or cardinality growth; sawtooth back to baseline = periodic burst (needs limit headroom, not a leak hunt).
- **A below-limit snapshot doesn't clear a limit**: a volume server OOMKilled at 240Mi while `kubectl top` read 183Mi. Judge headroom from the range-query peak.
- **Metrics-store memory** (openobserve): check cardinality first. O2 rejects name-less selectors (`metric name is required`), so count per metric: `prometheus_query -c 'count by (service_name) (<metric>)'`. Memory tracking series growth = drop series at the collector, not a bump.

## Decide and record

- Rationale goes in the group README component's `### Sizing` (`writing-yaml` Comments rules: observed number + derivation, never at the value). Trend-driven cases get a tracking issue with the data.
- The `pod_oom_killed` alert guards the ceiling meanwhile (http://mail.cloud.test).
