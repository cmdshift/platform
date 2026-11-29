# Namespace migration

The namespace conventions and the traps that bite during a namespace move (including the cloud cluster).

## The convention

**Operators install into a namespace named after their kustomization group.** One namespace per ops domain; cluster admins own the operators; user workloads land in `default`. `kube-system` and `flux-system` stay put (cluster plumbing + the pipeline itself), as do cilium/metrics-server/kubelet-csr-approver inside kube-system.

| Group kustomization | Namespace | Operators |
|---|---|---|
| `certificates` | `certificates` | cert-manager |
| `secrets` | `secrets` | external-secrets + ClusterSecretStore |
| `policies` | `policies` | kyverno + all PolicyException objects |
| `storage` | `storage` | local-path-provisioner |
| `observability` | `observability` | openobserve, openobserve-collector (agent DaemonSet + gateway Deployment), kube-state-metrics, metrics-server (installs into kube-system but its HelmRelease lives in the observability group by domain) |
| `autoscaling` | `kube-system` (cluster plumbing, no own namespace) | vpa recommender |
| `backups` | `backups` | velero, talos-backup (CronJob) |
| `security` | `security` | tetragon |
| `scanning` | `scanning` | trivy-operator |
| `datastores` | `datastores` | cloudnative-pg, opensearch-operator, strimzi-kafka-operator, valkey-operator |
| `access` | `access` | oauth2-proxy per admin app (`hubble-auth-proxy`, `openobserve-auth-proxy`) |

Secrets-server upload paths (`cluster/local/secrets/main.tf`) mirror the namespaces (`/www/<namespace>/<key>`) — when a namespace is born or renamed, the terraform path and the ExternalSecret's `key` move together.

## Rules

1. **Explicit `metadata.namespace` on every HelmRelease** — the HR's namespace *is* the release target namespace. Don't rely on kustomize `namespace:` transformers (they clobber explicit fields and are one silent move away from installing a release into the wrong ns).
2. **PolicyExceptions live in kyverno's namespace** (`features.policyExceptions.namespace`). Moving kyverno = moving every exception object.
3. **Zero-gap exception moves need manual sequencing** (policies-config prunes): a rename/move GCs the old-ns copies as soon as the new build applies — apply the exceptions **before** the kyverno release move, in separate reconciles, and expect the old-ns copies to disappear on the first post-flip reconcile. If a gap bites: PolicyExceptions are git-recoverable (revert + reconcile); the tripwire is `policy_report` failures going non-zero within one background-scan cycle.
4. **CNP + PSS labels move with the namespace**: a new namespace is born under the cluster-wide `default-deny` CCNP — its CNP (from `networking-config/`) must land before/at the same time as the first pods, and the `pod-security.kubernetes.io/enforce: privileged` label must be on the ns manifest if the operator needs it.

## Traps

### Wave-ordering deadlock (cert-manager shape)

`networking.yaml` `dependsOn: certificates` + the certificates CNP living in `networking-config` = a cycle when the namespace is born mid-migration: cert-manager pods crashloop (`dial tcp 10.96.0.1:443 i/o timeout`) because the CNP that allows apiserver egress can't apply until `certificates` goes Ready. On a fresh bootstrap this never bites (CNPs and workloads land in one wave); mid-migration the ns is born under default-deny. Fix: temporarily drop the `certificates` dependency from `networking.yaml`, reconcile so the CNP lands, restore the dependency. Any group whose CNP its own dependency chain blocks hits the same shape.

### kyverno exception propagation is not instantaneous

Editing a PolicyException's CEL + reconciling updates the object, and the admission-policy-generator logs the update — but the admission engine can keep evaluating the previous expression. Forcing another object update (an annotation bump via manifest) makes the engine re-pick-up. If an exception "should match but doesn't", bump the object before assuming the CEL is wrong.

### helm-controller terminal state replays, doesn't retry

Once `remediation.retries: 3` is exhausted, every subsequent `flux reconcile helmrelease` **replays the cached failure** ("terminal error: exceeded maximum retries: cannot remediate failed release") — it does not re-attempt even after the blocker is fixed. `flux suspend` + `flux resume` clears the counters and forces a fresh install. `helm_wait` surfaces the terminal message immediately instead of blind-polling.

### An old release resists GC (finalizer + uninstall hook)

A moved release's old HelmRelease can resist flux GC: hand-deleting it wedges on the `finalizers.fluxcd.io` finalizer because the uninstall runs a hook job that retries forever against deployments that are already deleted. Fix: clear the finalizer (`kubectl patch hr <name> -n <ns> --type=merge -p '{"metadata":{"finalizers":null}}'`) — safe when the uninstall's remaining work is namespace-scoped garbage that dies with the old namespace (helm-controller never uninstalls chart CRDs; cluster-scoped webhook configs are recreated by the new release).

### kustomize patches cannot change `metadata.namespace`

Strategic-merge patches treat `metadata.namespace` in the patch body as **selector data, not a merged field** — an SM patch silently leaves the resource in its original namespace. Every namespace relocation must be a JSON6902 `replace /metadata/namespace` patch. ClusterRoleBindings also need `subjects[0].namespace` moved or the operator loses RBAC.

### Stale-inventory health-check loop

When a kustomization moves *all* its resources to another namespace in one apply with `wait: true`, the health check can race the inventory update: it waits on the old namespace's (already GC'd) objects → `NotFound` → timeout → inventory never refreshes → every 5s retry re-waits on deleted objects forever. Break the loop with `wait: false` for one reconcile (let inventory + Ready reset), then restore `wait: true`. Secondary trap: a duplicate YAML key left by the edit fails the *parent* kustomization's build (`mapping key "wait" already defined`).

### Dry-run admission checks are only half the truth

`kubectl apply --dry-run=server` exercises the same webhooks — but pair it with the HR's real failure message: dry-runs can pass while the HR keeps failing because the failures are **replays** of a terminal state, not fresh denials. `helm_wait` reads both sides.

### A bundle Namespace renamed onto a managed namespace gets its labels pruned

When a bundle ships `Namespace: <bundle-system>` and a kustomization renames it onto a namespace the `namespaces` group owns, **two flux kustomizations apply the same Namespace as the same SSA field manager** (`kustomize-controller`) — whichever reconciles last rewrites the label map and **prunes the other's labels**. Losing a `pod-security.kubernetes.io/enforce: privileged` label this way denies pods at kubelet admission (`violates PodSecurity "baseline:latest"` — invisible to kyverno and to `policy_report`). Fix: a strategic-merge patch mirrors the namespace's load-bearing labels so both appliers declare the identical set. **Rule: when a kustomization renames a bundle Namespace onto a managed one, mirror the namespace's load-bearing labels into that kustomization's patch.** Triage fingerprint: install timeout + `FailedCreate` events citing PSS + `kubectl get ns <ns> --show-managed-fields -o json` showing a single `kustomize-controller` Apply entry whose label set is missing the PSS keys.

### Implicit kustomization generation for dirs without a `kustomization.yaml`

Kustomize-controller **auto-generates an implicit kustomization listing all YAMLs** for a build path with no `kustomization.yaml`; every dir in this tree has an explicit one. Consequence when a dir lacks one: a local `kustomize`/`kubectl kustomize` build **fails** while flux builds it fine — don't conclude the build is broken from a CLI failure. Triage: `flux build kustomization <name> --path <dir>` (validates with the same engine flux uses), or `kubectl -n flux-system describe kustomization <name>`. Opposite trap: `kubectl kustomize` on dirs WITH an explicit kustomization silently skips unlisted files — either way, flux is ground truth.

### Merged ResourceQuotas need a rename, not a stack

When two namespaces' quotas fold into one, the two `ResourceQuota/compute` objects can't both keep the name `compute` in the merged namespace: two quotas named `compute` would **both charge every pod** (quota admission charges against every matching quota), and kustomize refuses the duplicate resource id anyway. Rename one on merge (e.g. `logging-compute` in `observability-config/logging.resource-quota.yaml`).

## Migration wave order

storage → objects → observability → certificates (+ terraform secrets-server path) → secrets (store conditions swap) → backups → policies (sub-waves: exceptions-first, then release+values, then CNP) → delete old namespaces → docs. Rename secrets-server paths in the same wave as their ExternalSecret (single terraform apply, container recreates, ES keeps last-synced values through the gap).
