# flux

The flux v2 controllers (the `flux` HelmRelease, values in `clusters/local/flux/flux-values.yaml`) and `flux-config`: the `Bucket/main` source and the root `Kustomization/local`. `flux-config` is local-only and has no base dir; its files sit in `manifests/clusters/local/flux-config/`.

## flux

### Traps

- **Never suspend kustomizations**: a suspended tree reconciles nothing on rebuild, which breaks the one-shot rebuild.
- **A single transient failure mid-rollout is not a wedge**: re-poll before diagnosing; a terminating old pod counts as unavailable in the CR status.

### Facts

- **Source of truth chain**: local file → sync container (full `rc mirror --overwrite --remove` every 5s) → `flux` bucket on rustfs → `Bucket/main` → root `Kustomization/local` → children in dependency order. Pipeline mechanics and wedge recovery: the `pipeline-wedged` skill and [runbooks/local/pipeline-wedged.md](../../../runbooks/local/pipeline-wedged.md).
- **Single writer**: only the sync container writes the `flux` bucket (the `rustfs-ops` skill).
- **Polling is deliberately loose**: Bucket `main` 5m, root and child kustomizations 1h drift-heal, `retryInterval: 5s` everywhere. Propagation is event-driven (artifact change + `dependsOn` requeue at 5s), so the loose intervals cost no latency. They keep background reconciles from interleaving with interactive edits: a fast bucket poll can publish a half-mirrored artifact mid-edit, and the whole chain applies it. The bootstrap twins run 1m/10m until flux-config adopts them, which keeps fresh rebuilds fast. The cloud polling choice is in [clusters/cloud/notes.md](../../clusters/cloud/notes.md).
- **Alerting**: no notification Provider/Alert objects; they lose transient error events. Flux health alerts are O2 detectors on the controllers' scraped metrics: the flux pack in [observability-config](../observability-config/README.md) (`## openobserve-sync alerts`) and the `flux-controllers` scrape job in [observability](../observability/README.md) (`## openobserve-collector-gateway`).

## flux API

### Traps

- **`wait: true` ignores `spec.healthChecks`**: gate custom resources on real operator status with `spec.healthCheckExprs` (CEL; used on the `*-config` kustomizations). Copy expressions from the [flux CEL cheatsheet](https://fluxcd.io/flux/cheatsheets/cel-healthchecks/) (ClusterIssuer, ClusterSecretStore, …); only the apiVersion group is matched, and `kind` is optional for group-wide entries.
- **Empty conditions pass vacuously**: `.all` over `[]` is true, so a CR its operator hasn't reconciled yet reads Ready. Gate on the operator's single Ready condition knowing that.
- **Never wait on conditionless CRs** (TracingPolicy et al. have no status): the health check polls for the full `timeout` per attempt and fails with `no matches for kind` while the CRD exists. Find the loaded signal elsewhere (e.g. `tetra tracingpolicy list` + an alert).
- **Check new API fields against the on-cluster CRD schema before pushing**: `kubectl get crd <crd> -o jsonpath='{.spec.versions[0].schema.openAPIV3Schema.properties.spec.properties.<field>}'`. An undeclared field (e.g. `healthyWhen`) fails the root dry-run (`field not declared in schema`) and wedges the whole dependency chain. When unsure of a shape, fetch the upstream docs or CRD instead of guessing.
- **`kubectl kustomize` builds in every dir** (each carries an explicit `kustomization.yaml`), but a clean build is not a completeness check for what flux applies.
- **Kustomization `timeout` is the preemption window**: the controller serializes reconciles per object, so an in-flight health-check wait blocks a `requestedAt`-triggered reconcile for the whole `spec.timeout`. The tree uses `timeout: 3m`, with 2m/5m where deliberately set; a long timeout hides a stuck reconcile from the next fix.
- **Values CMs need the watch label**: helm-controller reacts to a values ConfigMap edit within seconds only when the CM carries `reconcile.fluxcd.io/watch: Enabled` (the default `--watch-configs-label-selector`; no controller args). A new values configMapGenerator without it silently falls back to interval-only pickup (rule: the `writing-yaml` skill; recovery: the `helmrelease-stuck` skill's `## Values didn't land`). Diagnose with `flux_triage` (attempted vs applied revision lag).
- **`flux reconcile kustomization <group> --with-source` blocks while the group's health is down** (it waits out the health checks), yet the kustomization still applies spec edits event-driven: the fix lands even though the command doesn't return. Run it in the background or poll with `flux_wait -c` instead of re-running.

## flux controllers

### Traps

- **Chart `securityContext` values replace, not merge**: setting any `securityContext` value swaps the chart's whole default block, so each controller section (`helmController`, `kustomizeController`, `sourceController`, `notificationController`) spells out the full container context. Setting only `runAsGroup` silently dropped `allowPrivilegeEscalation: false`, `capabilities.drop: ALL`, and `readOnlyRootFilesystem: true`; the pods stayed admission-legal, just unhardened.
- **A CVE fix boundary is the image build, not the release tag**: kustomize-controller v1.9.6 shipped after the brotli advisory but was built on alpine 3.23 before the bump, so its image carries vulnerable `brotli-libs` 1.2.0-r0 (CVE-2026-111497). Chart 2.20.0 (kustomize-controller v1.10.1, brotli-libs 1.2.1-r0) is the lowest fixed chart. Verify by reading `/lib/apk/db/installed` from the published image: flux SBOMs list Go modules only.

### Facts

- **Pod-level non-root** on every controller comes from the hardening baseline; the chart sets container level only.

### Sizing

- **Delivery controllers are burst-heavy**: starving source-, helm-, or kustomize-controller wedges the whole pipeline, so they carry 1000m CPU limits and 512Mi-1Gi memory limits (the `resource-sizing` skill).
- **helm-controller**: sawtooth 69-248Mi overnight; request 288Mi = P99 × 1.2, the 512Mi limit holds (peak 48%).
- **kustomize-controller**: steady 178Mi; 224Mi = P99 × 1.2, 512Mi limit. It is first in line for eviction under node pressure.
- **notification-controller**: steady 260Mi; 320Mi = P99 × 1.2.

## flux-config

### Traps

- **A bad edit to `local` or `main` wedges the pipeline silently**: everything keeps running and nothing applies. Fix forward (`kubectl -n flux-system edit kustomization local` / `edit bucket main`; the human runs it, since `opencode.jsonc` denies `kubectl edit`) and never delete either: the root has `deletionPolicy: Orphan`, but its absence stops all reconciliation.
- **`local.kustomization.yaml` is the one deliberately unregistered file**: flux can't own its own root pointer, so the root Kustomization CR is not a resource of the kustomization flux reconciles. The terraform bootstrap applies its HCL twin (`cluster/local/bootstrap/main.tf`, `ignore_changes = all`). `kustomization_audit` skips exactly that file by name; every other unregistered yaml is an orphan that never deploys.

### Facts

- **Never prune**: the `flux-config` kustomization runs `prune: false`, since pruning the root GCs the whole tree.
- **Adoption**: the `flux-config` kustomization runs `force: true`, adopting `local` and `main` from the bootstrap's helm-hook objects (`extraObjects`) on every fresh install. The bootstrap twins are minimal; flux-config converges both on first reconcile.
- **Root**: `local.kustomization.yaml` has `path: ./manifests/clusters/local`, `prune: true`, `deletionPolicy: Orphan`.
- **Bucket `main`**: endpoint `s3.cloud.test`, bucket `flux`, `insecure: true`, credentials from the `bucket-credentials` ExternalSecret.
