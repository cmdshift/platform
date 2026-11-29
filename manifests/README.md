# manifests

Flux-managed manifest tree; there is no `kubectl apply`. The sync container mirrors it into the `flux` bucket on rustfs, and the root `Kustomization/local` reconciles it (the terraform bootstrap creates it; the `flux-config` group adopts and owns it). Pipeline mechanics and wedge recovery: [runbooks/local/pipeline-wedged.md](../runbooks/local/pipeline-wedged.md).

Grep `^## <topic>` and read that section. Dated changes live in [CHANGELOG.md](../CHANGELOG.md), group decisions in each `bases/<group>/README.md`, procedures in `runbooks/local/`, and landmine dispatchers in `.agents/skills/`.

## Layout

### Traps

- **Root path twin**: the root Kustomization CR (`name: local`, `manifests/clusters/local/flux-config/local.kustomization.yaml`, `path: ./manifests/clusters/local`) and its bootstrap copy in `cluster/local/bootstrap/main.tf` are two copies of one pointer. Drift between them wedges bring-up.
- **Never pin a base**: every group Kustomization CR's `spec.path` is `./manifests/clusters/local/<group>`; the base comes in through the overlay's `resources:`. The `sources` overlay points at `../../../sources`, because `./manifests/sources` is not a flux build dir.

### Facts

- **`manifests/bases/<group>/`**: cluster-agnostic HelmReleases and generic manifests. No helm values and no `configMapGenerator`; those live in the overlay. Cluster-specific scalars are `${VAR}` tokens (`## ${VAR} tokens`).
- **`manifests/clusters/<cluster>/<group>/`**: the per-cluster overlay. It holds the group's helm values (`## valuesFrom`), a `kustomization.yaml` that layers `../../../bases/<group>` via `resources:`, and local-only manifests. Every group has one; valueless groups (`sources`, `crds`, `namespaces`) get a thin `resources:` kustomization. `flux-config` is local-only and has no base dir. Local overlay index: [clusters/local/README.md](clusters/local/README.md).
- **`manifests/sources/`**: shared HelmRepository/GitRepository pins; their README is `bases/sources/README.md`.
- **`manifests/clusters/cloud/`**: cloud-side notes only; no cloud cluster is built.
- Every dir carries an explicit `kustomization.yaml`, so `kubectl kustomize` works in every dir.
- **Namespace convention**: operators install into a namespace named after their kustomization group. Mapping, migration rules, and traps: [runbooks/local/namespace-migration.md](../runbooks/local/namespace-migration.md).

## Dependency order

### Traps

- **Unregistered namespaces are inert**: `bases/namespaces/` takes an explicit `resources:` list, and an unlisted `*.namespace.yaml` is silently not applied (`kustomization_audit` catches it).
- **Flux orders by `dependsOn` alone**: the root `kustomization.yaml` lists the CRs in dependency order for reading only.
- **No `monitoring.coreos.com` CRDs** are installed (no ServiceMonitor or PodMonitor). `bases/crds/` children are `prune: false`.

### Facts

- Each `clusters/local/<group>.yaml` is a flux Kustomization CR selecting the overlay `manifests/clusters/local/<group>/`. `X` installs the operator or release; `X-config` applies that group's config objects (CRs, StorageClasses, exceptions, CNPs, rules) and gates them on real operator status via `healthCheckExprs`.
- **Order**: namespaces · sources · crds → security → autoscaling → security-config → secrets → secrets-config → certificates → certificates-config → networking → networking-config → flux → flux-config → policies → policies-config → storage → storage-config → datastores → datastores-config → access → observability → observability-config → backups → backups-config → scanning → scanning-config.
- The first stretch (through `security-config`) is the gate: tetragon's agents and TracingPolicies land before any workload pod starts ([security/README.md](bases/security/README.md)), and the VPA CRDs land before the first group rendering VPAs ([autoscaling/README.md](bases/autoscaling/README.md)).
- **Kustomization CR knobs** carry their rationale in the owning group README, not the CR file: `never prune` (flux-config: deleting the root GCs the tree), `prune on purpose` (security-config TracingPolicies retire by file deletion; the policies-config test-bed posture with the `policy_report` tripwire), no `wait: true` on conditionless CRs, and the `force: true` bootstrap adoption: [flux](bases/flux/README.md), [security](bases/security/README.md), [policies-config](bases/policies-config/README.md).
- Every group under `bases/`, the `-config` groups included, carries a README: [networking](bases/networking/README.md) · [policies](bases/policies/README.md) · [secrets](bases/secrets/README.md) · [certificates](bases/certificates/README.md) · [storage](bases/storage/README.md) · [datastores](bases/datastores/README.md) · [observability](bases/observability/README.md) · [autoscaling](bases/autoscaling/README.md) · [backups](bases/backups/README.md) · [security](bases/security/README.md) · [scanning](bases/scanning/README.md) · [flux](bases/flux/README.md) · [crds](bases/crds/README.md) · [sources](bases/sources/README.md) · [namespaces](bases/namespaces/README.md) · [access](bases/access/README.md).

## Dependency rules

### Traps

- **Pod-running groups list `security-config` directly**: every group rendering a pod-creating kind names `security-config` in its own `dependsOn`, not transitively. `autoscaling` lists `security` instead, because `security-config` depends on it.
- **CRs never share a group with the release shipping their CRDs**: they live in a group that (transitively) `dependsOn` that release.
- **Admission-critical PolicyExceptions** go in the early `policies-config/` group. This rule is not mechanized.

### Facts

- `dependency_audit` checks these rules offline, before reconcile. It reads what each group renders, not what its CR claims. Dangling `dependsOn` names and cycles FAIL first. The API group → provider map lives in the tool; an unmapped API group FAILs.
- A group referencing an object another group renders (Namespace, StorageClass, ClusterSecretStore, ClusterIssuer, Gateway) (transitively) `dependsOn` that group; helm values count. The `local-path` StorageClasses are rendered by `storage-config`, not `storage`.

## valuesFrom

### Traps

- **Watch label**: every values `configMapGenerator` entry carries `labels: reconcile.fluxcd.io/watch: Enabled`. It makes helm-controller react to a values-CM edit within seconds of the CM applying; a new entry without it brings back silent staleness (the rule is in the `writing-yaml` skill). An unlabeled values CM is the `helmrelease-stuck` skill's case.
- **No name hash**: every entry sets `disableNameSuffixHash: true`. `valuesFrom` is not a kustomize-known name reference, so a content-hash suffix desyncs the hand-written reference.
- **`flux_wait` green is not the HR upgrade**: it gates the Kustomization applying the CM. Run `flux_wait` (rebuilds the CM), then `helm_wait` per release, and spot-check that the HR's `lastAttemptedConfigDigest` moved.
- **`helm_verify` on a base dir alone FAILs** on unresolved `valuesFrom`. Run it bare (every overlay) or on `clusters/local/<group>`.

### Facts

- Every HelmRelease ships values via `configMapGenerator` → `valuesFrom`. Values live in `clusters/local/<group>/<release>-values.yaml`, generated as `ConfigMap/<release>-values` by the overlay's `kustomization.yaml` with the two per-entry options above.
- Value rationale lives in the group's `bases/<group>/README.md`, one home per group even though the values sit in the overlay. Only the `# remove in the cloud` / `# true in the cloud` markers stay inline.
- `helm_verify` resolves `valuesFrom` refs locally and renders the exact file flux ships: it builds the group overlay with `kubectl kustomize`, following `resources:` into the base.

## Image tags

### Traps

- **An `image.tag` override without a recorded removal condition is the landmine**: a hand-pinned tag drifts silently, nothing watches it, and it outlives its justification. Every values image-tag override is a temporary exception whose named removal condition sits at the value and in the group README (precedent: the trivy override in [bases/scanning/README.md](bases/scanning/README.md)).

### Facts

- Chart bumps are preferred over values `image.tag` overrides: the chart takes currency and keeps the image on the upstream-tested pairing.
- Digest and fix-boundary verification when bumping: the `adopt-chart` skill's trap list.

## ${VAR} tokens

### Traps

- **Undefined tokens fail soft**: the controller leaves an undefined `${VAR}` as-is, so the gate is `dryrun_check`, which replicates the substitution locally and FAILs any surviving token.
- **Raw-base `cr_validate` fails on tokens** where the CRD field has a format regex (cilium FQDN `matchName`). Validate through `dryrun_check`, which substitutes first.
- **Tokens only in substituted groups**: `${VAR}` must not appear in a group whose CR has no `postBuild.substitute`, or it ships literally.
- **Not kustomize `vars:`**: kustomize core has no `${}`; its deprecated `vars:` uses `$(VAR)`. Don't use it.
- **Scalar strings only**: substitution is envsubst, the same boundary as kustomize `replacements`. Booleans and lists need overlay patches.

### Facts

- A base value that varies per cluster (companion endpoints, region, cluster name) is a literal `${VAR_NAME}`. The group's flux Kustomization CR substitutes it via `spec.postBuild.substitute`, with the values inline in `clusters/local/<group>.yaml`, so the base stays build-neutral and the values are per-cluster by construction.
- Token names are `SCREAMING_SNAKE` and match the CR's substitute map; every substituted group gets `postBuild.substitute`. Substituted groups: `networking-config` (companion FQDNs) and `backups` (S3 endpoint, region, cluster name).

## Kustomize builds

### Traps

- **Registration is explicit**: every yaml in a dir is listed in that dir's `kustomization.yaml` `resources:` (values files excepted: they are generator inputs). An unlisted file is silently not built, and flux prunes it from the cluster. `kustomization_audit` FAILs unreferenced yaml.
- **`kubectl kustomize` is not a completeness check** for what flux applies, even though every dir builds locally.
- **Generated ConfigMaps stay under ~250KB**: kustomize-controller's client-side-apply dry-run embeds object content in `last-applied-configuration` (~256KB cap, not the 1MiB CM data limit), and one oversize object fails the whole group's dry-run. Split large generated content (dashboards, rules) by domain into separate `configMapGenerator` entries; `dryrun_check` reports the failing object.
- **No kustomize `namespace:` transformers**: they clobber explicit fields. Every HelmRelease sets `metadata.namespace`, the release target. Sole exception: `bases/datastores/kustomization.yaml` sets `namespace: datastores`, and every HelmRelease there pins that namespace explicitly.
- **Schema-less CRDs swallow typos**: a CRD with `x-kubernetes-preserve-unknown-fields` accepts a typo'd `spec` field, which passes `cr_validate` and is silently dropped by the operator. Check field names against the chart values the operator maps onto, and verify the rendered workload.
- **An in-place edit of a mounted generated ConfigMap does not promptly refresh the consuming pod's volume** (observed 5+ min stale, pods healthy, no errors): rollout-restart the workload after editing a mounted CM. Values CMs (`valuesFrom`, helm-consumed, never mounted) re-trigger via the watch label instead.

### Facts

- **CR-managed workloads** (none deployed): resources and securityContext go in the CR spec, not helm values.

## Comments and markers

### Traps

- **Markers are exact strings**: `# remove in the cloud` and `# true in the cloud` flag deliberately local-only settings at the value; greps depend on the spelling. A new marker obligates an entry in [manifests/clusters/cloud/notes.md](clusters/cloud/notes.md), where the cloud-side actions are collected. Never repurpose the markers for ordinary rationale.

### Facts

- **Comment rules**: default no comment, max 3 lines. Explanations live in the nearest README (the group README), never in a manifest comment. `cmdshift/platform#N` refs live only in CHANGELOG, commits, PRs, and issues. Full rules: the `writing-yaml` skill; worked examples and the marker vocabulary: [runbooks/local/code-comments.md](../runbooks/local/code-comments.md).

## Compute quotas

### Traps

- **ResourceQuota admission ignores PolicyExceptions**: kyverno skips exception-exempt containers, but quota admission does not, and a quota-denied create wedges the controller. LimitRange defaults are not dead code: a namespace with exception-exempt containers needs one as the defaults source. `observability` carries `LimitRange/compute-defaults` (`bases/observability-config/logging.limit-range.yaml`) for that case.
- **Fit the quota first**: a deployment over its namespace's quota shows as StartError/FailedCreate with `exceeded quota`. Add the workload and bump the quota in the same change.
- **Every quota charges every pod**: `observability` carries `compute` and `logging-compute` (`logging.resource-quota.yaml`); quota names must differ, and each quota must clear the full namespace pod set ([observability-config/README.md](bases/observability-config/README.md)).

### Facts

- Every workload namespace carries `ResourceQuota/compute` in its group's `-config/` dir as `<group>.resource-quota.yaml` (observability-config: `resource-quota.yaml`), listed in that kustomization's `resources:`.
- Sizing: requests 2× the audited aggregate requests plus headroom, limits ≥ the current limits sum with burst headroom, pods ≈ 2× the running count. Evidence numbers live in each `bases/<group>-config/README.md`.
- Cloud-side LimitRange framing: [manifests/clusters/cloud/notes.md](clusters/cloud/notes.md).

## Admission policy

### Traps

- **Don't "fix" excepted workloads**: the PolicyExceptions in `policies-config/` cover deliberate Talos-in-Docker settings.
- **GeneratingPolicies generate nothing in kube-system**: a kyverno CEL policy's fine-grained webhook inherits `config.webhooks.namespaceSelector` from the kyverno values, which excludes kube-system. Details: [policies-config/README.md](bases/policies-config/README.md).

### Facts

- All 13 kyverno ValidatingPolicies run in Deny mode. Requirements (requests/limits, pinned tags, runAsNonRoot, seccomp, caps dropped) and per-policy details: [policies/README.md](bases/policies/README.md). New-workload checklist: [runbooks/local/adding-a-workload.md](../runbooks/local/adding-a-workload.md).
- PolicyExceptions live in `policies-config/`, with kyverno, per the namespace convention.
- **PDB baseline**: every multi-replica workload has a PodDisruptionBudget (`maxUnavailable: 1`). The `auto-pod-disruption-budget-multi-replica` GeneratingPolicy in `policies-config/` (the only generate rule) creates it in flux-managed namespaces; kube-system workloads get explicit manifests there. Escape hatch: label the workload `pdb.kyverno.io/skip: "true"`.

## Hardening deviations

The NSA-guidance hardening settings stay in the manifests. Each deviation below is deliberate, maps to a kyverno PolicyException or an upstream/CRD limitation, and is the baseline the hardening tools audit against (tetragon: runtime, trivy-operator: static, kube-bench: episodic CIS). Keep it current when adding workloads.

### Traps

- **Explicit container-level `runAsGroup` is the common gap**: charts set pod-level non-root or uid only, leaving gid implicit 0. Set uid and gid explicitly wherever the chart allows; fix first, exception second (metrics-server cleared its finding with container-level `runAsGroup: 1000`).
- **The flux2 chart securityContext replaces, not merges**: templates hardcode container-sc defaults behind an if/else. Spell out the full map, or APE/caps/roFS silently drop.
- **Non-root retrofits need a numeric `runAsUser`** when the image declares a bare username (`USER "nobody"`, velero's `cnb`), because kubelet can't verify `runAsNonRoot` against it. Pre-existing root-owned PVC data needs a one-time `chown` (helper-pod pattern).
- **velero pod securityContext stays pod-legal**: the chart only exposes pod-level `securityContext` and renders it into its CRD-upgrade hook jobs, where `allowPrivilegeEscalation` is not a legal pod field (SSA rejects it, the helm upgrade fails). Keep it to runAsNonRoot/runAsUser/seccompProfile.

### Facts

- **velero**: pod-level `runAsNonRoot: true, runAsUser: 1002`; the node-agent container keeps its own override. The velero container is hardened via the chart's `containerSecurityContext` (APE false, caps drop ALL, seccomp), which the kopia maintenance Jobs (velero 1.18) copy. Only the node-agent container stays privileged (`# remove in the cloud`); the aws-plugin initContainer keeps the chart's settings. Maintenance-Job details: [backups/README.md](bases/backups/README.md).
- **openobserve-collector agent DaemonSet**: runs as root with host-path mounts (`/var/log/pods`, container logs, `/hostfs` for hostmetrics), because the image declares no USER and the filelog/hostmetrics presets need host log and procfs access. `allow-openobserve-collector-host-access` (host-path/nonroot/caps, name-prefix match) is the host-log deviation. The gateway Deployment runs fully hardened (nonroot, roFS, caps dropped).
- **Kubernetes/Talos defaults**: the `system:*` discovery/basic-user ClusterRoleBindings, `cluster-admin → system:masters`, and Talos-rendered statics are stock bootstrap, not manifest-owned.
- **ConfigMap regex false positives**: findings on config keys (cilium-config, the kyverno and logging CMs) are verified non-credentials.

## Out-of-cluster companions

### Traps

- **Cluster consumers stay on plain :80**: the flux bucket, ESO store, velero BSL, and registry mirror use :80 deliberately. :80 redirects only browsers (User-Agent contains `Mozilla/5.0`) to https, so machine clients are unaffected.

### Facts

- rustfs S3, the secrets server, the `load` haproxy, mailpit, the sync container, the caching registry, and rauthy are terraform/docker in `cluster/local/`; none exists in the cloud. Their endpoints feed the CNP `toFQDNs` rules, the Bucket endpoint, the ClusterSecretStore URL, O2's SMTP host, and the BSL `s3Url`; cloud-side values: [manifests/clusters/cloud/notes.md](clusters/cloud/notes.md).
- The `*.cloud.test` companions serve dual-mode: https on :443 (TLS terminated at the `load` haproxy, with a `*.cloud.test` wildcard leaf from the platform intermediate) alongside plain :80.
- Rauthy (`auth.cloud.test`) is the single OIDC issuer for the kube-apiserver (no Dex). The `access/` group maps its `groups` claim to RBAC ([access/README.md](bases/access/README.md)).
- Topology and landmines: [runbooks/local/cluster-rebuild.md](../runbooks/local/cluster-rebuild.md).
