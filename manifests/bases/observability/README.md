# observability

The OpenObserve (O2) stack: the store and UI, two OpenTelemetry collectors, kube-state-metrics, and metrics-server. Quotas, VPAs, and the openobserve-sync Job live in [observability-config](../observability-config/README.md).

## observability

### Traps

- **Values CMs need the watch label**: every values configMapGenerator entry carries `reconcile.fluxcd.io/watch: Enabled`, so a values-only edit re-triggers its HR within seconds. A CM without the label goes stale silently (the `writing-yaml` skill owns the rule).
- **Digest check**: `kubectl get hr openobserve -o jsonpath='{.status.lastAttemptedConfigDigest}'` moves within seconds of a real values change. It hashes the parsed values, so a comment-only or reorder edit never moves it. A frozen digest on a real change means the CM is unlabeled (`kubectl get cm <release>-values --show-labels`). Recovery: reconcile, then `kubectl annotate --overwrite` the requestedAt annotation (`flux annotate` doesn't exist), then suspend → `helm uninstall` → resume, or bounce the group. For openobserve, suspend the HR first and annotate second, so the rollout queues until resume instead of SIGKILLing SQLite. `flux_triage` shows attempted-vs-applied lag and `helm_wait` gives the per-release verdict; the `flux_wait`-before-`helm_wait` ordering lives in the `platform-workflow` skill.
- **Generated CMs stay under ~250KB**: kustomize-controller's client-side-apply dry-run copies the object into the `last-applied-configuration` annotation (~256KB cap). That cap is separate from the 1MiB CM data limit and the 1MB helm release-secret cap ([adopt-chart skill](../../../.agents/skills/adopt-chart/SKILL.md)); a CM can pass both and still fail it. A 420KB dashboard JSON failed the whole group's dry-run with a confusing Job error.
- **Range-query gap clusters are environment outages** (host sleep, a dead store companion), not query bugs ([tools/bin README](../../../tools/bin/README.md)).

### Facts

- **Store**: O2 is the metrics and log store. Its Prometheus-compatible API (`/api/default/prometheus/api/v1/...`) backs `prometheus_query` and `cpu_audit`'s throttle check; its `_search` SQL API backs `log_query`. Both use Basic auth (`O2_AUTH_BASIC`) and the hardcoded org `default` (no `X-Scope-OrgID`).
- **Labels**: the OTel receiver translates standard target labels (`job` → `service_name`, `instance` → `service_instance_id`); metric-defined labels survive.
- **Streams**: container logs land in one `k8s_logs` stream (event fields inside `body`, k8s identity as flat columns); apiserver audit in `k8s_audit`; k8s events in `k8s_events`.
- **Flow**: the agent DaemonSet ships pod logs, audit logs, and host/kubelet/cluster metrics; the gateway Deployment takes OTLP (traces, app metrics), runs the prometheus scrape jobs and the events watch. Both push to `openobserve:5080`. O2 native alerts mail through O2's built-in SMTP to the mailpit companion.
- **UI**: O2's built-in UI serves dashboards behind the `openobserve-auth-proxy` cookie gate ([access README](../access/README.md)).
- **Namespace**: everything runs in `observability` except metrics-server (kube-system).
- **Cloud**: the manifests port as-is; the deltas (S3 endpoint and TLS, SMTP relay) are in [clusters/cloud/notes.md](../../clusters/cloud/notes.md).

## openobserve

### Traps

- **The config CM is a hardcoded key allowlist**: the `openobserve-standalone` chart silently drops unknown `config.*` keys. Env-only flags ride `extraEnv`: all five `ZO_SMTP_*` keys (the allowlist has none), `ZO_DATA_TMP_DIR`, and `ZO_COMPACT_FILE_LIST_DUMP_ENABLED`. Explicit `extraEnv` beats envFrom.
- **`ZO_PROMETHEUS_ENABLED` defaults to `"false"`** in the chart: `/metrics` serves an empty 200 (not an auth failure: a 401 would flip `up` to 0), so the gateway's `openobserve` job shows `up=1` with `scrape_samples_scraped=0` and no `zo_*` series reach O2. It is `"true"` in `config:` (the key is in the allowlist). Metric names keep the `zo_` prefix on v1.1.2. Some families register on first use: `zo_compact_*` after the first compactor cycle (600s; pending-jobs 300s), `zo_query_memory_cache_{used_bytes,files}` after the first search that loads parquet into the memory cache. Absent is not broken for those; check after a cycle.
- **`ZO_COLS_PER_RECORD_LIMIT` is pinned at 1000**: the chart's `config` default (200) overrides the app's own default (1000), and O2 hard-drops (HTTP 400, no retry) a heterogeneous batch with more distinct keys than the limit — a 4,279-item from-beginning backfill batch (570 columns) was discarded whole, permanently losing the affected pods' startup lines until a forced re-read. Wide batches come from first-discovery backfills and per-line-unique JSON keys; the guard comment sits at the value.
- **`/tmp` emptyDir is required**: O2 writes temp files there under `readOnlyRootFilesystem: true`; without the `extraVolumes` emptyDir, restart and recreate crash.
- **Graceful replacement only**: never force-delete or live-patch the pod (flux owns the template). A SIGKILLed replacement kills SQLite mid-write and every restart fails replaying the WAL with `stream cache failed: disk I/O error (6410)`; the volume is healthy (a dd test wrote 250MB/s; upstream openobserve/openobserve#14590). Normal churn (helm upgrade, rollout, requestedAt annotate) is safe.

### Facts

- **Shape**: `fullnameOverride: openobserve`, single node (`ZO_LOCAL_MODE`), distroless (binary `/openobserve`, no shell). Image `v1.2.0` by explicit `image.oss.tag` pin — chart 1.1.8 pins appVersion v1.1.2, and the pin drops when a chart ships v1.2.x (the image-tags rule: [manifests README](../../README.md) `## Image tags`); the removal condition sits at the value.
- **Alert delivery**: `ZO_SMTP_*` env to `smtp.cloud.test:25`; `ZO_SMTP_ENCRYPTION: ""` is plain SMTP. `ZO_SKIP_SSRF_CHECKS` is unset because no destination points in-cluster; set it only if one does.
- **Email destinations**: `{"name", "type": "email", "emails": [...], "template"}` (template optional), with no per-destination SMTP fields. Recipients must be org members; the root user `admin@cloud.test` (one admin identity across rauthy and O2, set in `cluster/local/secrets/locals.tf`) is implicitly one.
- **Metadata is disposable**: dashboards, alerts, and destinations live in Git and re-sync after pod churn; data lives in rustfs.

## openobserve chart

### Traps

- **Image host is the real registry**: `o2cr.ai` is a 302 façade to `public.ecr.aws/zinclabs/openobserve`, and angos v1.12.2 doesn't follow cross-registry redirects (a cache miss returns `not found`; no knob). Values use the mapped `ecr` upstream, and `registry_map` (`cluster/local/registry/locals.tf`) deliberately has no o2cr.ai stanza. The same rule holds for any image host that is a redirect façade.
- **Chart pin**: SQLite metadata migration chains break across chart minor bumps; test a bump on a fork of the PVC first. The 1.0.1 → 1.1.8 render-diff was chart-bump metadata, a new report-server Secret (`ZO_REPORT_SERVER_SECRET`), `ZO_SYNTHETICS_ENABLED "true"`, `ZO_GRPC_MAX_MESSAGE_SIZE "32"`, SSRF/profiling/alert-concurrency keys, and 5 config keys moved CM → Secret; volumes, `volumeClaimTemplates`, probes, and securityContext were byte-identical and the minio subchart stays disabled (rustfs is the store).

## openobserve storage

### Traps

- **Retention defaults to 3650 days** (`ZO_COMPACT_DATA_RETENTION_DAYS`), a silent disk-full; it is `"10"` (the sizing audits want ≥10d of trend; the rustfs volume's host disk had 168GB free of 230GB). Retention runs inside the compactor (`src/service/compact/retention.rs`), so `ZO_COMPACT_ENABLED` must stay `"true"` or retention is dead.
- **Cross-device rename kills compaction**: the compactor renames download temp files from `ZO_DATA_TMP_DIR` (default `<data_dir>/tmp/`, on the `/data` PVC) into `ZO_DATA_CACHE_DIR` (the `cache` emptyDir). Across mounts every merge logs `Invalid cross-device link (os error 18)` / `download file to cache err … skip file` and skips its sources. `ZO_DATA_TMP_DIR` is `/var/lib/openobserve-cache/tmp/`, on the cache volume (v1.1.2 skips `.tmp` files at startup and wipes the tmp dir at every start).
- **The file-list dump is not a rebuild fast path**: with `ZO_COMPACT_FILE_LIST_DUMP_ENABLED` the compactor dumps per-stream file_list entries to `files/{org}/file_list/<stream>_<type>/` parquets and replaces the raw SQLite rows with one pointer row. Only MERGED dump parquets serve (the Filelist merge stamps the KV min/max the union predicate needs); raw hourly dumps recover as dead 0/0 pointer rows, and the ~8h merge lag makes the newest dumped hours unservable — the recovery procedure and timings: [velero-backups runbook](../../../runbooks/local/velero-backups.md) "OpenObserve data recovery".
- **A fresh instance does not load the file list** (v1.1.2 and v1.2.0 alike). Rebuild recovery is `recover-file-list --insert` per prefix (dump prefix plus per-stream re-lists), run in-pod with `kubectl exec … -- /openobserve recover-file-list …` (`--account ""` is the default account; no writable path beyond `/tmp` needed).

### Facts

- **PVC**: 5Gi local-path at `/data` holds SQLite metadata and WAL only. Parquet data lives in rustfs (`ZO_LOCAL_MODE_STORAGE: s3`, `http://s3.cloud.test`, bucket `openobserve`, region `local`, path-style).
- **Backups skip the PVC**: the `pvcs` Schedule's volume policy skips it by its `app.kubernetes.io/{instance,name}` labels (the policy outranks the pod annotation), so a chart bump that renames those labels needs the policy updated. The pod annotation `backup.velero.io/backup-volumes-excludes: data` covers ad-hoc backups made without the policy. A live backup of this PVC fails ~90% through with an empty data-path error and churns ~7GB of kopia per run.
- **PVC loss is a rebuild, not a restore**: what the PVC, rustfs, and Git each hold, the procedure, timings, and the measured RPO are in the [velero-backups runbook](../../../runbooks/local/velero-backups.md) "OpenObserve data recovery".

## openobserve sizing

### Sizing

- **Resources**: requests 500m CPU / 2Gi, limits 4 CPU / 7Gi. The CPU request is lean because the quota charges requests (3 CPU per quota) and O2 reads host cores anyway; the 4-core limit is the burst cap.
- **Memory request**: 7d P99 1562Mi × 1.2 = 1875Mi, VPA target 1850Mi → 2Gi.
- **Memory limit is not 1.5×**: the memory caches (`ZO_MEMORY_CACHE_MAX_SIZE` and `ZO_MEMORY_CACHE_DATAFUSION_MAX_SIZE`, 1536 + 1536 MB) compete with ingest for the same limit and alone approach 1.5× of the request; 7Gi keeps burst headroom.
- **Disk cache is the relief valve**: `ZO_DISK_CACHE_MAX_SIZE` 1024 MB on the 2Gi `cache` emptyDir (`cache.sizeLimit`).
- **Tune internal knobs before sizing**: the memtable default (25% of container memory) overflowed on the first scrape cycle with ~1,400 streams (`MemoryTableOverflowError` 503s), so `ZO_MEM_TABLE_MAX_SIZE` is 1024. Thread caps (dump 2, move 2, merge 1) and long intervals (file push 300s, file retention 600s, compaction 600s) keep zstd and merge bursts small. 60s compaction cycles burned ~830m sustained CPU; the current shape runs ~120m, so don't drop the compaction interval below 600s.

## openobserve-credentials

### Traps

- **One credential source**: the O2 root credential lives only in the secrets-server payload `observability/openobserve-credentials` (`cluster/local/secrets/locals.tf`). No token is inlined anywhere.
- **A stale secret 401s every O2 export**: after a credential change, restart the collectors (`rollout restart`); ESO refreshes the secret, and no values edit is needed.

### Facts

- **Keys**: `ZO_ROOT_USER_EMAIL` / `ZO_ROOT_USER_PASSWORD` (the chart's `auth.existingRootUserSecret`), and `O2_AUTH_BASIC` = `Basic ` + base64(email:password), computed in terraform from the same locals (never hand-typed; re-derived on the next apply).
- **Refresh**: the ExternalSecret uses `dataFrom: extract` (1m refresh), so new payload keys appear in the k8s secret without a manifest change.
- **S3**: `openobserve-s3-credentials` carries the S3 keys; `extraEnv` maps `ZO_S3_ACCESS_KEY` / `ZO_S3_SECRET_KEY` from it, overriding the chart's empty `auth.ZO_S3_*` placeholders.
- **Consumers**: the collectors inject `O2_AUTH_BASIC` via `extraEnvs` and expand `${env:O2_AUTH_BASIC}` in the otlphttp headers at startup; the openobserve-sync Job reads `ZO_ROOT_USER_EMAIL` / `ZO_ROOT_USER_PASSWORD`; `prometheus_query` and `log_query` read `O2_AUTH_BASIC` live (cached, one refetch on 401).

## openobserve-collector

### Traps

- **Not the o2 `openobserve-collector` chart**: it requires the opentelemetry-operator, which is rejected. The plain `otel/opentelemetry-collector` chart (0.183.2) has release-global `mode` and `config`, so each mode is its own HelmRelease: agent (daemonset) and gateway (deployment), both in `openobserve-collector.helm-release.yaml`.
- **`clusterRole.rules` appends to the preset rules**: add, don't replace.
- **The chart validates its values schema**: an unknown top-level key (`additional properties ... not allowed`) fails the upgrade.
- **RBAC via Role/RoleBinding can silently not apply after ServiceAccount churn**: recreating the bindings never flips `kubectl auth can-i`; a dedicated ClusterRole+ClusterRoleBinding is the reliable path (this release's `clusterRole.rules` values).

### Facts

- **Image**: no `image.tag` pin; the image follows the chart appVersion (0.165.0), so collector bumps are chart-only. Contrib ≥ 0.165.0 carries the amqp091-go CVE fixes.
- **Auth**: otlphttp exporters send `Authorization: ${env:O2_AUTH_BASIC}`; `extraEnvs` injects it from `secret/openobserve-credentials` (the chart itself interpolates `${env:MY_POD_IP}` the same way).
- **Shared values**: `rewriteDeprecatedComponentNames: false` pins the explicit component names; `exporters.debug: null` drops the chart's noisy debug exporter; jaeger/zipkin receivers are nulled.
- **Telemetry resource attributes** sit under the chart's `telemetry.resourceAttributes` key; the values files touch neither it nor `config.service.telemetry`.

## openobserve-collector-agent

### Traps

- **kubeletstats utilization needs `nodes/proxy`** beyond the preset's `nodes/stats`: with `extra_metadata_labels` the summary scrape hits the kubelet `/pods` endpoint and 403s without it (`resource=nodes, subresource(s)=[pods proxy]`). The values grant `nodes/stats`, `nodes/proxy`, `nodes/metrics`.
- **Utilization metrics are opt-in**: stock presets ship `system.cpu.utilization` / `system.memory.utilization` (hostmetrics `metrics:` blocks) and `k8s.pod.*_utilization` (kubeletstats `metrics:` block) off; the o2 community dashboards and alerts read them. `metric_groups` (node/pod/container/volume) is required for the summary path they derive from. kubeletstats never emits `k8s_pod_cpu_utilization`.
- **`transform/node_metrics` never clobbers**: `k8s_node_name` (from `MY_NODE_NAME`, fieldRef `spec.nodeName`) is stamped on `system.*` only, because the `k8s_cluster` receiver's `k8s_node_condition_*` series already carry node labels. A second, nil-guarded statement fills `k8s.pod.*` series only where `k8s_node_name == nil`: static pods' kubelet summary UID differs from the API mirror-pod UID, so k8sattributes never enriches kube-apiserver, kube-controller-manager, or kube-scheduler. The fill is correct by construction (each pod scrapes only its own kubelet) and scoped to `^k8s\.pod\.`: node-level kubeletstats series carry the node natively, and static pods have no container series. The remaining static-pod enrichment gap (cluster UID, service identity) is accepted.

### Facts

- **Mode**: daemonset (tolerates all taints), `runAsUser: 0` with host access; the `allow-openobserve-collector-host-access` PolicyException covers admission. The logsCollection preset mounts `/var/log` and `/var/lib/docker/containers`.
- **Pipelines**: `logs` (filelog → k8sattributes → `transform/parse_json` → `k8s_logs`); `logs/audit` (`filelog/audit` → `k8s_audit`); `metrics` (hostmetrics + kubeletstats, `memory_limiter` → `transform/node_metrics` → `batch`). All ingest ports are disabled and the otlp/prometheus/jaeger/zipkin receivers nulled: the agent receives nothing.
- **Cluster metrics**: the clusterMetrics preset's `k8s_cluster` receiver emits `k8s_node_condition_*` (`node_not_ready` reads `k8s_node_condition_ready`) and is leader-elected in daemonset mode, so the replicas don't duplicate.

### Sizing

- Requests 64m / 144Mi (VPA target 63m / 138Mi; 7d per-pod P99 89–106Mi); limits 500m / 512Mi keep `memory_limiter` headroom.

## openobserve-collector-agent audit

### Traps

- **Audit redaction runs on `body`**: O2 stores and queries the raw body string, so attribute-level deletion still ships values. `json_parser` parses to `body` with `on_error: drop` (a malformed line shipped raw would carry secret values), then nil-guarded `remove` ops drop `requestObject` / `responseObject` / `object` on secret events with `on_error: send`. A remove of an absent field errors the read batch (silent data loss), and the `!= nil` guards keep absent-field removes from even attempting.
- **No transform on `logs/audit`**: O2 flattens the map body into `body_*` columns itself; a transform-side attribute merge double-stores every field.
- **The audit dir is 0700 with 0600 files**: root with all caps dropped can't read it, so the container adds `DAC_READ_SEARCH`.

### Facts

- **Audit source**: the apiserver writes `/var/log/audit/kube/*.log` on ctrl only, outside the `/var/log/pods` layout. The `audit-logs` hostPath mount is read-only with `DirectoryOrCreate`, which leaves worker mounts idle. `start_at: end`: forward-only, no backfill. The node audit policy logs secret mutations at RequestResponse (full secret `data`); the node-local file stays complete, and the shipped copy is Metadata-equivalent (decision: [security README](../security/README.md)).
- **Pipeline**: `filelog/audit` → `logs/audit` (`memory_limiter`, `batch`) → `otlphttp/openobserve_audit` (`stream-name: k8s_audit`), a dedicated stream (clean filter surface, no bleed from O2's self-logged query plans) with no k8sattributes (events are node-local, not pod logs).

## openobserve-collector-agent filelog

### Traps

- **Filelog reads from the beginning with persisted offsets**: an explicit `filelog` receiver (`start_at: beginning`, `storage: file_storage` on a hostPath state dir, `/var/lib/openobserve-collector/filestorage`) replaces the chart-default `start_at: end`, so pods starting before their node's agent keep their startup lines (drill-verified), and agent restarts resume from the bbolt offsets with zero re-ingestion (drill-verified by DISTINCT-row checks). First-ever discovery of a file reads it whole — a one-time backfill burst bounded by kubelet rotation (10Mi × 5 files per container). An empty O2 window still doesn't prove a pod logged nothing: downstream drops exist (the column-limit trap in `## openobserve`); check `kubectl logs` before blaming the receiver.
- **The `container` parser operator is load-bearing for association**: it parses the `/var/log/pods/<ns>_<pod>_<uid>/<container>/<run>.log` path into `k8s.pod.ip` / `k8s.pod.uid` resource attributes that the k8sattributes preset's `pod_association` matches on — dropping or altering it breaks pod enrichment silently, and the `include` glob must stay on the pods layout.
- **The `exclude` line is release-name-derived** (namespace + `fullnameOverride` + chart name → `/var/log/pods/observability_openobserve-collector-agent*_*/opentelemetry-collector/*.log`): a future `fullnameOverride` change silently breaks it. Accepted.
- **The state dir is node fs**: hostPath, `DirectoryOrCreate` (root-owned 0755, writable by the uid-0 agent). Node-fs writes go through `docker cp`, which preserves source ownership — the ownership landmine and the stdin-tar repair: [nodes README](../../../cluster/local/nodes/README.md) `## nodes`.

## openobserve-collector-gateway

### Traps

- **kubernetes_sd needs discovery RBAC**: services/endpoints/endpointslices/pods/nodes/namespaces get/list/watch. The preset role covers only k8sattributes' pods; without the rest every scrape job resolves zero targets while the pod stays healthy.
- **Kubelet, cadvisor, and apiserver scrapes**: `nodes/metrics`, `nodes/proxy`, `nodes/stats` (SAR on the node subresource) plus `nonResourceURLs: [/metrics]` get for the apiserver job.
- **Job names are load-bearing**: the o2 community dashboards and alerts select on them. Keep-rules select on `namespace;labels;port-name` (instance = release name); control-plane jobs keep upstream wiring (https, SA bearer token, port remap).
- **Headless Services need `role: endpoints`**: the trivy-operator metrics Service is headless, so service-role SD resolves to the pod IP and dials port 80 while metrics serve on 8080 behind a named targetPort (`connection refused`, `up=0`). Endpoint-role SD with a `__meta_kubernetes_endpoint_port_name` keep carries the translation.
- **Sequential keep rules are AND**: the cadvisor keep regex passes `container_fs_*` and the `container_cpu_cfs_*` families in one rule (`cpu_audit` reads `container_cpu_cfs_throttled_periods_total`); a second keep rule never sees what the first dropped.
- **flux-controllers selects on `__meta_kubernetes_pod_label_app`** (regex alternation): flux pod templates carry only `app: <controller>`; the `app.kubernetes.io/*` labels sit on the Deployment. Metrics port is named `http-prom` (8080 is http). The flux detectors read `controller_runtime_reconcile_total` from this job.
- **`up` green proves metrics flow, not that every scraper is alive**: duplicate scrape families (a second collector carrying overlapping job families) keep a dead collector's series green. After any scrape-coverage merge or split, check `kubectl -n observability get pods` and quota FailedCreate events, not just the store.

### Facts

- **Ingest**: OTLP gRPC 4317 / HTTP 4318 with hostPorts (traces and app metrics); cadvisor stays on the gateway for the `container_fs_*` families (the agent covers kubeletstats). Cadvisor series carry native `namespace` / `pod` / `node` labels, not `k8s_*`.
- **Events watch**: `k8sobjects/events` watches `events.k8s.io` only (no core/v1 duplicates) into `logs/events` → `k8s_events`. Real-time only: no backfill, events during gateway downtime are lost, the watch starts at the current resource version. `replicaCount: 1`, so no leader election is needed. RBAC: `events.k8s.io` events get/list/watch (403 at connect without it).
- **`transform/events`**: `severity_text` ← `body.object.type` verbatim (`Normal` / `Warning`, what the Events dashboard groups on); `severity_number` 9 (`SEVERITY_NUMBER_INFO`) or 13 (`SEVERITY_NUMBER_WARN`). Upstream ships no severity transform. `error_mode: ignore`, like every transform here.

### Sizing

- Requests 25m / 400Mi (7d P99 329Mi × 1.2 = 395Mi, VPA 392Mi; CPU live 5–16m, VPA 23m); limits 1 CPU / 1536Mi, because the `memory_limiter` preset is 80% of the limit and needs headroom above WAL spikes.

## kube-state-metrics

### Facts

- Standalone release scraped by the gateway's `kube-state-metrics` job (the agent's clusterMetrics preset runs its own receiver). Container uid/gid 65534 set explicitly (the image declares `USER nobody`).

### Sizing

- Request 48Mi (7d P99 35Mi × 1.2 = 42Mi, VPA 47Mi); limit 144Mi keeps series-growth headroom (a 79Mi max was observed).

## metrics-server

### Facts

- The usage side of the sizing stack (the VPA recommender is the [autoscaling](../autoscaling/README.md) group). Installs into kube-system; its HelmRelease lives here by domain and its values CM in kube-system. It stays out of `autoscaling` because its kubelet TLS scrape needs the `certificates` group's CSR approver.
- `--logging-format=json` (platform JSON-logging convention); `runAsGroup: 1000` sets uid+gid explicitly at container level (`runAsNonRoot` alone isn't enough; NSA baseline).
