# observability-config

Local config for the [observability](../observability/README.md) group: two namespace quotas, the LimitRange, the VPAs, and the openobserve-sync Job, the GitOps path for O2 destinations, streams, dashboards, and alerts.

## observability-config

### Facts

- **Ordering**: the `observability-config` kustomization dependsOn `observability`, so the sync Job runs after openobserve is ingesting.
- **Registration**: `kustomization.yaml` lists every resource explicitly, including `openobserve-sync/`.

## quotas

### Traps

- **Two quotas, never folded or renamed to one name**: `ResourceQuota/compute` and `ResourceQuota/logging-compute` both admit every pod in the namespace, so each must clear the full pod set; keep them in lockstep. Two objects both named `compute` would double-charge every pod.
- **Quota admission ignores PolicyExceptions**: kyverno skips exception-exempt containers, but quota admission fails any container without requests/limits. `LimitRange/compute-defaults` (`logging.limit-range.yaml`) fills that gap; mechanics in the [adding-a-workload runbook](../../../runbooks/local/adding-a-workload.md).
- **A quota-exceeded ReplicaSet does not self-heal** when the quota is raised; annotate the stuck RS.
- **Quota FailedCreate events are a workload-health signal**: a quota-exceeded workload shows fewer pods than desired with no errors in the metrics; scan `kubectl get events --field-selector reason=FailedCreate` when a workload is short pods.

### Facts

- **Both quotas**: requests 3 CPU / 10Gi, limits 20 CPU / 16Gi, 32 pods.
- **LimitRange defaults**: request 10m / 24Mi, limit 200m / 64Mi per container, sized from a config-reloader sidecar audit.

### Sizing

- Steady-state request sum ~2.9Gi (2928Mi), ~70% headroom under each 10Gi quota; re-verify the sums when a workload joins the namespace. Per-workload derivations are in the observability README's component `### Sizing` blocks (openobserve 2Gi, gateway 400Mi, agent 144Mi, kube-state-metrics 48Mi).

## vertical-pod-autoscalers

### Facts

- One VPA each for openobserve, the collector agent, the collector gateway, and kube-state-metrics; all Off mode (recommendations only, never mutation). Policy: [autoscaling README](../autoscaling/README.md).

## openobserve-sync

### Traps

- **Re-run trigger is the configMapGenerator hash suffix** plus `kustomize.toolkit.fluxcd.io/force: Enabled` on the Job. A completed Job never re-runs otherwise; any script, stream, dashboard, alert, or destination edit changes a CM name, so flux deletes and recreates the Job.
- **`dryrun_check` can't validate a changed Job pod template**: the field is immutable, so a server dry-run fails with "field is immutable". The force annotation's delete-and-recreate is the designed path; treat that failure on this Job as expected noise and verify at `flux_wait`.
- **`dryrun_check` fails any braced `${VAR}` in the embedded script** (a postBuild-token false positive; flux substitutes only declared vars). Write embedded shell unbraced (`AUTH="$O2_USER:$O2_PASS"`).
- **kyverno `deny-shell-entrypoint` rejects an explicit shell in `command`** (`["/bin/sh", "/script/sync.sh"]`). The Job runs `["/script/sync.sh"]` directly (CM `defaultMode` 0555, the shebang interprets; container-init execs escape pod-scoped tetragon). The scanning group's `allow-trivy-scan-jobs` is the documented exception.
- **Artifact freshness**: `sync_wait` proves bucket parity, not the source artifact. When a fix must land now, `flux reconcile source bucket main` before `flux_wait`.

### Facts

- **Scope**: the only GitOps path for O2 destinations, streams, dashboards, and alerts (OSS O2 has no CRDs, CLI, or Terraform). Calls the O2 REST API.
- **Image**: `platform/openobserve-sync:default` (alpine + curl + jq), built by `cluster/local/images/`. `scripts/sync.sh` (POSIX sh, small named functions) rides a configMapGenerator CM, so script edits reconcile through flux with no terraform round-trip.
- **Flow**: destinations → stream seeding → dashboards → alerts; per reconciled kind, Git-absent live objects are deleted first, then each Git object is PUT (differs), created (absent), or skipped (identical) — never wiped, so a no-op run changes nothing and alert state (`level_since`, silence) survives. Streams stay existence-gated, seed-only.
- **Auth**: env from `secret/openobserve-credentials` (`ZO_ROOT_USER_EMAIL` / `ZO_ROOT_USER_PASSWORD`). No ServiceAccount; `automountServiceAccountToken: false`.
- **API shapes**: the v2 alerts path is `/api/v2/{org}/alerts` (v2 before the org segment; `/api/{org}/v2/alerts` 404s). List endpoints wrap: alerts `{"list":[…]}`, dashboards `{"dashboards":[…]}`.
- **Destination**: one `email` destination (`destinations/email.json`), recipient `admin@cloud.test`, the root user and so an implicit org member.

## openobserve-sync streams

### Traps

- **`POST /api/{org}/<stream>/_json` is logs-only**: seeding a metrics stream name through it creates a phantom logs stream, and the v2 alerts API (bound to the alert's `stream_type`) still answers `Stream not found` (404). Metrics streams seed via `POST /api/{org}/ingest/metrics/_json` with `[{"__name__":"<stream>","__type__":"gauge","value":0,"_timestamp":...}]`; `__type__` locks on the first record.
- **The sync stops at the first alert whose stream is missing**: a Git-only alert's creation retries the stream boundedly, then a `404 Stream … not found` exits 1 (BackoffLimitExceeded). Every later alert stays uncreated and the `observability-config` health check goes red.
- **Lazily materialized streams abort a rebuild's re-seed**: `kube_pod_container_status_waiting_reason`, `kube_pod_container_status_terminated_reason`, `kube_job_failed`, `velero_repo_maintenance_failure_total`, and `trivy_image_vulnerabilities` only appear on their first event. `streams/lazily-materialized-streams.json` seeds them as 0-gauges (0 never matches a reason-filtered alert). After an O2 PVC rebuild, the first sync run surfaces any new missing stream the same way; add it to that file instead of hand-seeding O2.
- **Never seed a timestamp gauge with 0** (it reads as "last success at epoch 0"): `velero_backup_last_successful_timestamp` carries `"seed": "now"`. Seed rows carry no labels, so they can't match a selector like `{schedule="pvcs"}`.
- **The `up` stream is never seeded**: no fake `up=1` rows.

### Facts

- **Pattern**: each dashboard or alert stream ships in `streams/<name>.json`, a JSON array of `{"stream": "<name>", "type": "metrics"|"logs"}` (optional `"seed"`). The script existence-gates each entry with `GET streams?type=<type>` and seeds only missing ones (metrics value 0, so no alert fires on a seed; logs via `/<stream>/_json`). Streams also auto-create on first ingest of the right type.
- **`streams/kubernetes-events.json`** seeds `k8s_events` for O2-rebuild recovery; normally the gateway already feeds it and the Job logs `stream exists: k8s_events`.

## openobserve-sync dashboards

### Traps

- **Dashboards are reconciled by title**: each Git dashboard is diffed against its live GET-by-id body (Git-owned, O2-storable fields only) and PUT on drift — UI edits lose on the next run, and a live dashboard absent from Git is deleted. The PUT needs `?folder=&hash=` query params (the hash comes from the same GET-by-id and rotates per update; a path-only PUT 500s).
- **List entries are dual-field**: entry-level `dashboard_id` (snake) plus a version-nested body (camel `dashboardId`). The id lookup walks both (`(.dashboardId // .dashboard_id // empty)`, re-fetched per file — concurrent sync runs race a stale snapshot); a missed lookup sends the create path to a duplicate. GET-by-id nests the dashboard under `.v` + the entry's `version` — never a hardcoded slot (top-level `.title` / `.dashboardId` are null).
- **Every panel query's `fields.stream` must be a non-null string**: `"stream": null` fails the whole POST with 422 `invalid type: null, expected a string`. Pure-PromQL queries still name their primary metric there.
- **Each generated CM has its own ~256KB last-applied cap**, so dashboards split by domain into separate configMapGenerator entries. `kubernetes-clusters-overview.json` rides its own `openobserve-sync-dashboards-overview` CM at the nested `/dashboards/overview` mount (`sync.sh` uses a recursive `find /dashboards`). Minified (237,258 B) it escapes to ≈260.6KB against the 262,144-byte cap; `dryrun_check` is the authoritative verdict. Keep splitting as dashboards grow.

### Facts

- **Set**: `openobserve-sync-dashboards` holds 12 files; the overview CM holds 1. `Host Metrics`, `Kubernetes / Node (Pods)` (variable stream `k8s_pod_memory_working_set`), `Kubernetes / Events`, and `Kubernetes Clusters Overview` come from the o2 dashboards repo, adapted to per-node groupings.
- **Node identity**: hostmetrics series carry `k8s_node_name`, so `Kubernetes  / Nodes` CPU%/Mem% panels use `system_{cpu,memory}_utilization` per node and storage panels `sum by (k8s_node_name[, device])`. Cadvisor `container_fs_*` carry native labels, so `Kubernetes  / Namespaces` disk panels use `namespace`, not `k8s_namespace_name`.
- **`OpenObserve Internals`** is the O2 self-monitoring dashboard; its Query-Cache panels drop the `pod=~".*querier.*"` selectors (`openobserve-0` is role=all). `OpenObserve Infrastructure` is not synced: 56/62 panels filter on distributed-role pod names and 6 read `k8s_pod_cpu_utilization`, which kubeletstats never emits. Re-adapt only for a distributed O2 or a fixed source.
- **Clusters Overview** drops the two `_o2_service_graph` panels ("Custom Resource Definitions" Panel_ID6551210, "VPAs" Panel_ID8517410; no traces emitter or CRD watch exists) and the emptied "Custom Resources" tab. The Overview tab's "CRDs" panel (a `kube_*` counter) stays.
- **`Kubernetes / Events`** reads `k8s_events` (real-time watch, no backfill); `severity` holds raw `Normal` / `Warning`.

## openobserve-sync alerts

### Traps

- **Alerts are reconciled by name**: the list is summary-only (diff via GET-by-id); each Git detector diffs on Git-owned, O2-storable fields (O2 drops Git provenance keys `title`/`severity`/`docs_url`/`source`) and PUT on drift — a Git edit lands on the next run, alert state preserved; a live alert absent from Git is deleted.
- **O2 v1.1.2 alert semantics**: a zero-row `<`/`<=` gate records a firing but sends no mail (absence must return a series, `absent_over_time`); every single-threshold alert lands `[critical]` ("Warning:" prefixes are text only); `row_template` isn't rendered — shape series with `max by (…)` to name the object (`job_failed` uses `namespace, job_name`); evaluation is immediate at creation, aligned to `frequency`, paused during `silence`; `period` is a look-back window, not a `for:`.
- **Gauges that appear only after a first success need an absence arm**: `velero_backup_last_successful_timestamp` emits only after a fully successful backup (PartiallyFailed never writes it). `velero_backup_stale` uses `… or absent_over_time(…{schedule="pvcs"}[26h])`, with `max_over_time` on the staleness arm.
- **PartiallyFailed lands in the partial-failure counter**, not the failure counter; a rule on the failure counter alone misses failed volume data.
- **One-shot spikes don't page**: `increase(<counter>[window]) > 0` fires only on deltas, so historical nonzero counters are safe (`velero_repo_maintenance_failed` relies on it); sustained windows (`min_over_time`) filter transient dips (`node_not_ready` requires 5m NotReady); a rebuild's runc fork kills fire `tetragon_enforcement_kill` once (expected, security README `## tetragon events`).
- **Check what a controller exports before alerting**: flux v2.7-era controllers (source v1.9.2, helm v1.6.2) don't export `gotk_resource_info`. Never seed-fake a missing metric.

### Facts

- **Set**: 22 detector JSONs in `alerts/`, one per file; delivery O2 → SMTP → mailpit. A new detector is a JSON file there; the CM hash re-triggers the Job.
- **`watchdog`** always fires; its silence in mailpit is the one signal that survives a broken detector stack.
- **Flux pack** (`o2-alerts-library` fluxcd, CC-BY-4.0, from awesome-prometheus-alerts): `flux_helmrelease_failure`, `flux_kustomization_failure`, `flux_source_issue` read `increase(controller_runtime_reconcile_total{result="error"}[15m]) > 0` with a per-kind `controller` regex (`helmrelease` / `kustomization` / `gitrepository|helmrepository|bucket|ocirepository`). Keep the source block verbatim; descriptions are operator guidance. Beyond reconcile errors, the upstream path is kube-state-metrics `flux_resource_info` (fluxcd/flux2-monitoring-example#35). `flux_image_issue` is parked: image automation runs `create: false`, so its stream never exists.
- **Scanning**: `trivy_critical_image_vulnerabilities` is active ([scanning README](../scanning/README.md)).
- **Security**: `bpf_activity` is a logs-stream SQL presence detector on tetragon `bpf-activity` policy events in `k8s_logs` (any event outside kube-system/security, `destinations: ["email"]`; [security-config README](../security-config/README.md)).
