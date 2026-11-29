# scanning

trivy-operator (static posture scanning) with its built-in trivy-server. Values live in `clusters/local/scanning/trivy-values.yaml` via configMapGenerator → `valuesFrom`, the release spec staying minimal; the quota, VPAs, and vendored compliance specs in [scanning-config](../scanning-config/README.md).

## scanning

### Traps

- **Group splits must sweep the observability gateway's scrape relabels**: the trivy-operator scrape job's namespace keep-filter must name `scanning`. A stale filter means the `trivy_image_vulnerabilities` stream never materializes and `trivy_critical_image_vulnerabilities` can never fire.
- **Group splits must carry every CNP rule**: the scanning CNP's intra-ns :4954 rule is what lets scans run at all (`## trivy-server`).

### Facts

- **Why its own group**: tetragon's dependency set stays minimal, so `security` bootstraps early (the rebuild-ordering landmine in the [security README](../security/README.md)). This group carries the `storage-config` dependency for the trivy-server PVC.
- **Namespace PSS is `privileged`**: scan pods run non-root 65534 via `scanJobPodTemplate*`, but the chart also renders admission-controller-mutating scaffolding that predates the hardening pass. Revisit `restricted` once the chart's job template is audited end to end. Kyverno deviations are scoped by `allow-trivy-scan-jobs` ([namespaces](../namespaces/README.md)).
- **CNP**: `networking-config/scanning.cilium-network-policy.yaml` ([networking-config](../networking-config/README.md) `## scanning`).
- **Alert**: `ignoreUnfixed: false` gives the full picture on purpose. `trivy_critical_image_vulnerabilities` (O2 detector, [observability-config](../observability-config/README.md)) is informational: CRITICAL only, platform namespaces (the regex includes `datastores|scanning`), `max_over_time(30m)` to hold through rescan-gap flaps.
- **Cold-start race on a fresh rebuild** is expected and self-heals, except the status-less ClusterSbomReport (the `cluster-rebuild` skill; [runbooks/local/cluster-rebuild.md](../../../runbooks/local/cluster-rebuild.md)).

## trivy-operator

### Traps

- **Read the chart's `values.yaml`, not the docs site** (the site the chart URL points at is v0.3.0-era). The chart is schema-less, so `helm template` doesn't reject key typos.
- **Misplaced values keys are silently ignored**: operator pod resources are top-level `resources`, not `operator.resources`; `scanJobsConcurrentLimit` and `scanJobTTL` are `operator.` keys, not `trivyOperator.`. Only inspecting the render catches them.
- **Scan Jobs run in `scanning`** (chart default `scanJobsInSameNamespace: false`): there they fall under the scanning CNP, the `allow-trivy-scan-jobs` PolicyException, and the quota. In each workload's namespace they had no CNP egress and `deny-shell-entrypoint` denied them.
- **The operator caches its trivy config at startup**: a values-only edit + green reconcile updates the release but not the running config. If scan behavior doesn't change, `kubectl rollout restart deploy/trivy-operator -n scanning`.
- **The metrics Service is headless** (chart default), so the gateway scrape job needs `role: endpoints`. `role: service` resolves the headless DNS to the pod IP and dials the declared port 80, while metrics serve on 8080 behind a named targetPort: silent `connection refused`, `up=0`.

### Facts

- **Values re-trigger the HR within seconds**: the values CM carries `reconcile.fluxcd.io/watch: Enabled` (rule: the `writing-yaml` skill; an unlabeled generator's remedy: the `helmrelease-stuck` skill). `flux reconcile helmrelease trivy-operator -n scanning --with-source` is the optional force-it-now lever.
- **CIS compliance and infra assessment are off on purpose** (`infraAssessmentScannerEnabled: false`, `compliance.specs: []`): node-collector Jobs mount standard-Linux paths, Talos is neither, and the hostPath mounts would be admission-denied. The NSA and PSS baseline/restricted specs are vendored in scanning-config.
- **Jobs**: `scanJobsConcurrentLimit: 3`, `scanJobTTL: 10m` (TTL-deletes finished Jobs).

### Sizing

- Requests 25m/448Mi, limits 1000m/672Mi: 7d P99 283Mi, max 333Mi, VPA target 454Mi → request max(P99 × 1.2, VPA), limit 1.5×.

## trivy-operator scan jobs

### Traps

- **Scan Jobs need the `scanJobPodTemplate*` values**: the operator hardcodes an empty pod-level securityContext, so without `trivyOperator.scanJobPodTemplatePodSecurityContext` / `…ContainerSecurityContext` kyverno denies every scan Job and scanning silently never runs. `runAsUser: 65534` is load-bearing: the image declares `USER root`, and bare `runAsNonRoot` fails the kubelet image-USER check.
- **Size scan Jobs for the worst image in the fleet**: scan pods mirror the target's container list. `trivy.resources` 100m/512Mi requests, 500m/768Mi limits come from OOM evidence, verified by a forced rescan; bursts peak ~768Mi.
- **Shell wrappers are by design**: the operator-generated scan Jobs exec `/bin/sh -c` (no values knob); `allow-trivy-scan-jobs` (policies-config, namespace `scanning`) excepts them from `deny-shell-entrypoint`. They also escape pod-scoped tetragon enforcement (container-init gap), so `exec-deny-list-scanning` covers only the operator and server pods.

## trivy-operator registry

### Traps

- **Every pull path runs through the caching registry, and under the wildcard node mirror (`skipFallback: true`) that is mandatory**: a registry outside the angos upstream map hard-fails at image pull, with no direct-pull fallback. Fix with a `registry_map` entry in `cluster/local/registry/locals.tf` + `terraform apply` (mechanics: the cluster-rebuild runbook). Mapped is not working: reg.kyverno.io's pull-through 404s silently, hence kyverno's ghcr.io override ([policies README](../policies/README.md) `## kyverno`).
- **The chart default `mirror.gcr.io` isn't mapped**: tool images set `image.registry` / `trivy.image.registry: docker.io`; scan-job targets use the `trivy.registry.mirror` string rewrite (`ghcr.io/x` → `registry.cloud.test/ghcr/x`), listing both `docker.io` and `index.docker.io` (the normalized form of docker.io refs); the DBs pull via `dbRegistry: registry.cloud.test` + `dbRepository: docker/aquasec/trivy-db` (and the java-db twins).
- **The insecure flags are load-bearing**: the cache is plain HTTP via haproxy, so `trivy.insecureRegistries`, `operator.builtInServerRegistryInsecure`, and `dbRepositoryInsecure: "true"` stay set. `*.cloud.test` also serves :443, but the registry's cluster-side pull path is :80.

### Facts

- **Image override**: `trivy.image.tag: "0.76.2"` on top of the chart's 0.76.1, whose image predates the Alpine 3.24.3 rebuild and carries vulnerable `brotli-libs` 1.2.0-r0 (CVE-2026-111497); 0.76.2 has 1.2.1-r0 (live `apk info`). Removal condition: drop the tag when the chart defaults trivy ≥ 0.76.2. The operator calls trivy with `--format json`, so the 0.76 report-template break (sprig `getHostByName` removal, aquasecurity/trivy#11206) doesn't apply. Server and scan Jobs share the tag.

## trivy-operator scan queue

### Traps

- **Failed scans never requeue**: an OOMKilled or failed scan Job is TTL-deleted, the report caches block a rescan (`OPERATOR_SCANNER_REPORT_TTL=24h`, `OPERATOR_CACHE_REPORT_TTL=120h`), and the controller resync doesn't recreate failed scans. Force a rescan by deleting any one sibling VulnerabilityReport of that workload.
- **A wholesale re-scan after any bump is the 24h report TTL, not the scanner**: `OPERATOR_SCANNER_REPORT_TTL` GCs older reports and re-queues their workloads. A batch expiring at once (~90 workloads at 3 concurrent, ~10 min per scan) drains in ~5-6h. The slot race is unfair (one channel goroutine), so a workload can starve for hours (4.5h observed). Waiting is the fix.
- **A workload can reconcile green while its scan never requeues**: scan Job names are deterministic (`scan-vulnerabilityreport-<hash(owner)>`), so a stale completed Job makes the re-submit hit `AlreadyExists`, which is swallowed. A template change landing while pods are still creating skips the same way (`ErrNoRunningPods`). The operator's startup sync re-enqueues everything missing current-revision reports: `kubectl rollout restart deploy/trivy-operator -n scanning`.
- **Report creationTimestamp is not scan freshness**: reports persist across template revisions via in-place updates. Judge freshness by the artifact tag/digest and the `resource-spec-hash` label.
- **`policy_report` failure spikes on just-finished scan pods** are the TTL window racing the background scan: re-check after `scanJobTTL` before diagnosing.
- **Operator-orphan Jobs in other namespaces flag forever**: completed scan Jobs stranded outside `scanning` (the reaper never sees them, and `allow-trivy-scan-jobs` can't skip them) need deleting by hand.

### Facts

- `Unable to parse container` WARNs are the compliance/SBOM flow tripping on pods mid-creation (empty imageID digest); harmless for vulnerability reports.

## trivy-server

### Traps

- **The intra-ns :4954 rule is load-bearing**: the operator's `TrivyServerAvaliable()` health check and the scan Jobs' DB queries go pod → `trivy-service:4954` (a values comment saying 4975 is stale). If cilium drops the probe, the negative result is cached (`TRIVY_SERVER_HEALTH_CHECK_CACHE_EXPIRATION`, 10h) and submission silently requeues at V(1): zero scan Jobs, zero reports, no loud errors. Debug: `logDevMode: true` exposes the V(1) decisions; probe the server port from a pod in the namespace before assuming an operator bug.
- **A group naming `storageClassName: local-path` depends on `storage-config`**, never just `storage`: the StorageClasses live in the config group, and without the edge the trivy-server PVC sits Pending.
- **Server and operator stay co-located**: the chart hardcodes the built-in server URL to the operator's namespace (`trivy.serverURL` applies only in non-builtin mode), unless a postRenderers patch is added.
- **The 5Gi local-path PVC can't expand in place**: the trivy-db cache peaks ~3GB during a DB-update double-buffer; keep the headroom.

### Facts

- **`operator.builtInTrivyServer: true`**: a StatefulSet + local-path PVC caching trivy-db and java-db, so scan Jobs query the server instead of downloading ~75MB of DB each. Non-root 65534, roFS, caps dropped.

### Sizing

- Requests 15m/64Mi, limits 500m/96Mi: 7d P99 39Mi × 1.2, VPA target 61Mi; limit 1.5×.
