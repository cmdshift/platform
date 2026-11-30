# Adopting a chart

The `adopt-chart` skill holds the procedure (import, size check, admission, patching, verify) and one rule per trap. This runbook holds the detail behind it: helper verdicts, CRD-split mechanics, operator-adoption shapes, and removal residue. Live operator facts: [datastores README](../../manifests/bases/datastores/README.md); pin re-inventory: [dependency-inventory.md](dependency-inventory.md).

## Import and pins

- **Name the local helm repo after its future `sources/` HelmRepository.** `helm_verify` resolves sources from the cluster's source CRs into its own temp dir, so the local import is a convenience: it turns every lookup (`helm search repo`, `helm show values`, `helm template`) into one command.
- **`helm_verify` index fetches are on-miss**: it probes the local index, runs one scoped `helm repo update`, then gives the verdict. A failed fetch is a FAIL, never a stale index that yields a phantom "version not in index".
- **Bitnami is not an alternative source**: the free `bitnamicharts` catalog is frozen.
- **OCI repos have no index to search**: Docker Hub gates `tags/list`, so enumerate with exact-version probes or Artifact Hub.

## Release-secret cap and CRD splits

- **Measure, don't estimate**: a gzipped-size estimate (~420KB) predicted safety for a chart whose install then failed at the 1MB cap; helm-controller's secret storage doesn't behave like `gzip | base64`.
- **Charts that ship `crds/`** need `install.crds: Create` / `upgrade.crds: CreateReplace` on the HelmRelease: flux defaults to create-only, so a chart bump would skip CRD upgrades (vpa, valkey, strimzi, cilium, and kyverno carry the shape). A chart that renders CRDs from `templates/` can be asked upstream to move them into `crds/`.
- **Vendoring rendered CRDs** into `manifests/bases/crds/` with `crd.enable: false` works but adds a regen step on every bump, which is why the child-kustomization build ("Operator adoption") is preferred.
- **Raw manifests via kustomization** (`bundle.yaml`) involve no release secret at all: the answer for a chart whose CRDs alone are ~2.5MB of its manifest.
- **Generated ConfigMaps cap at ~256KB in the kustomize-controller dry-run**: client-side apply embeds the content in `last-applied-configuration`, a different check from the 1MiB data limit. A 420KB dashboard JSON failed a whole group's dry-run with a confusing Job error. Keep each generated CM well under ~250KB and split large content across configMapGenerator entries; `dryrun_check` names the failing object instead of stopping at kubectl's first failure.

## Admission

- **Uninstall hooks are admission-checked**: pre-delete and finalizer hook Jobs run on delete, and a denied one fails uninstall remediation and wedges the HR in `uninstalling` (helm: "Could not determine release state"). Size them with the install hooks. Recovery: the `helmrelease-stuck` ladder; if the flux delete still leaves the release deployed (the pre-delete hook race), a direct `helm uninstall <release> -n <ns>` finishes it.
- **A hook container with no resources knob** gets a HelmRelease `postRenderers` SMP on the named container, verified against the post-rendered output locally (kustomize build over the helm render): an SMP that matches nothing reproduces the identical admission denial, and the message doesn't say which container. Security contexts may still flow via values (a chart can merge top-level `podSecurityContext`/`containerSecurityContext` into hook pods), and a chart toggle may skip the hook outright.
- **Git templates ≠ the released chart**: a chart's main branch shipped two hook Jobs where the released chart shipped one combined. Render the pinned version from the repo index.
- **Security-context knobs differ per chart, even within one upstream repo**: one chart exposes `securityContext`/`containerSecurityContext` values while its sibling needs `podTemplate.merge`/`container.merge`.
- **No-USER images** need an explicit `runAsUser` (65534) for `runAsNonRoot`; local-path PVCs are 0777, so a file store stays writable.
- **Non-idempotent debug pods**: a bootstrap script testing `[ -s file ]` misses symlinks, so `ln` aborts a `-ec` script and the pod crash-loops on restart. Disable a debug-only pod instead of carrying a command override.
- **Chart pod labels aren't guaranteed**: strimzi ships legacy labels with no `app.kubernetes.io/instance`, so `exec-deny-list-datastores` would have silently missed its pods — check the rendered pod template labels against the deny-list selector on every adoption. Adding the label via values exposed the opposite trap: the operator's entrypoint execs `env → bash → cluster_operator_run.sh`, and enforcement killed it at startup (same-second exit 137, empty logs). A shell-entrypoint chain can't stay in an interpreter-killing deny-list; the strimzi exclusion rationale lives in the security-config README.
- **A chart's secondary pods are admission-checked too**: velero's kopia repo-maintenance Jobs render with no resources and no securityContext knob, and the velero PolicyException didn't cover them — the Jobs were never created, silently. Render the chart's Job objects (install and uninstall) and check each against the exceptions and the quota.

## Patching what values can't express

- **Kustomization over raw manifests**: seccomp and image pins go in strategic-merge patches (containers merge by name), RBAC additions in JSON6902 `op: add, path: /rules/-` (`ClusterRole.rules` is atomic).
- **Helm path**: a HelmRelease `postRenderers` SMP on the named container (Admission above).

## Values-surface and image traps

- **Unknown values keys are silently dropped** by schema-less charts: trivy-operator adopted clean yet ignored three misplaced keys ([scanning README](../../manifests/bases/scanning/README.md) `## trivy-operator`), caught only by inspecting the render; a missing object after a green install is the other tell. Values ride a plain values file + configMapGenerator → `valuesFrom`, which `helm_verify` resolves.
- **Chart `flags` maps are schema-less too**: a flag removed upstream keeps flowing from values. Verify flag names against the image's `--help`: `docker run --rm --entrypoint <binary> <image>:<tag> <subcommand> --help`.
- **A default registry outside the pull-through map hard-fails at pull**: override to a mapped upstream with identical content (kyverno's `reg.kyverno.io` → `global.image.registry: ghcr.io`, [policies README](../../manifests/bases/policies/README.md) `## kyverno`). Map mechanics: [cluster-rebuild.md](cluster-rebuild.md) "Companions: the caching registry".
- **Versioned tags may live on one registry only, with different prefixes** (ghcr-only and without the `v`, while the Docker Hub repos lagged). A `not found` pull means check the registry's real tag list before anything else.
- **A chart with a `config:` values block can silently install its example config when the block is missing**: healthy pods, zero errors, no data flow (the generated config CM sat unreferenced beside it). The rendered ConfigMap, not the values file, is the source of truth for what the workload runs.

## Verify before pushing

- **`helm_verify manifests/clusters/local/<group> <release>`** builds the overlay with `kubectl kustomize`, following `resources:` into the base HelmRelease and generating the values ConfigMaps, so the render is what flux ships. A bare `helm_verify` runs every group overlay, each built on its own (the full-tree gate); `helm_verify '' <release>` finds the release in whichever overlay holds it. Pointing it at a base dir FAILs on unresolved `valuesFrom` (the values live in the overlay).
- **Render by hand with the real values** to eyeball hook Jobs and securityContext placement:

```
helm template <release> <chart> --namespace <ns> -f .agents/temp/release-values.yaml
kubectl get crd <crd> -o jsonpath='{.spec.versions[0].schema.openAPIV3Schema.properties.spec.properties.<field>}'   # new-to-you field vs the on-cluster schema
```

- **Schema-less charts**: `helm_verify` catches template errors, not key typos; cross-check surprise diffs against the chart's `values.yaml`, and run `cr_validate` on any CR the chart introduces.

## Operator adoption

Each install channel, with its traps:

- **Clean chart** (valkey-operator): CRDs in `crds/` (install-only, no cap risk), no hook Jobs, admission-clean defaults. Values can still nest silently (`metrics.` keys).
- **Oversized CRDs in `templates/`** (cloudnative-pg, 1.27MB rendered): `crds.create: false` plus a `cnpg-crds` child Kustomization (crds group, `prune: false`) building upstream `config/crd` at a pinned GitRepository tag kept in lockstep with the chart's appVersion; post-split release 43KB. Before switching, verify the build is load-restrictor-safe (no `../` out of `config/crd`) and semantically identical to the chart's CRDs (canonical JSON diff; the only expected delta is the chart-injected `helm.sh/resource-policy: keep`). The child needs `dependsOn: sources`, with no ordering against the operator unless the chart render-looks-up its CRDs.
- **`install.crds: Skip` governs only `crds/`**: CRDs rendered from `templates/`, including a `.Files.Get` of a file generated at package time (present in the released chart only, not in git), stop only with the chart's own knob (e.g. `skipCRDs: true`). A wholesale `config/crd` build also applies upstream's compat patches, so a CRD can carry an extra served version; that is fine when it matches upstream's own kustomize output. Some upstreams tag without a `v` prefix.
- **Oversized CRDs that fit once a deprecated API is off** (opensearch-operator, `legacyAPI.enabled: false`): [datastores README](../../manifests/bases/datastores/README.md) `## opensearch-operator`. Check what upstream's buildable dir carries before reaching for a child kustomization: it can ship a stale copy of a foreign CRD.
- **Chartless kustomize-overlay operator**: an upstream `config/default` with `../` base refs can't build from a GitRepository (flux's kustomize load restrictor), and with no release YAMLs the answer is vendoring the rendered `kubectl kustomize config/default` output (built from a tag checkout) into the group dir. Patches in the group `kustomization.yaml` fix:
  - the images transformer, which must pin real tags (versioned tags may live on one registry only);
  - the namespace transformer's gaps: it doesn't rewrite Namespace objects (`$patch: delete`), cert-manager `inject-ca-from` annotations, or Certificate `dnsNames` (bake `<ns>.svc` at render time). Patch all three and verify with `kubectl kustomize` (zero refs to the upstream namespace);
  - upstream objects with placeholder values and no consumer (a `metrics-certs` Certificate): delete them instead of patching.
- **Multi-engine operators are rejected**: the repo takes single-purpose operators. An aborted install's landmines:
  - a chart that `lookup`s its own CRD at render and ships none (no `crds/` dir, no crds chart) fails install until the CRDs are established: a separate crds chart, vendored CRDs in the `crds` group, or a `crds/` dir;
  - a container with no securityContext and no knob takes the postRenderers SMP (verify locally);
  - cleanup: the partial apply leaves operator CRs behind even after uninstall remediation, and the `crds` group's `prune: false` leaves the CRDs; both need manual deletion. Deleting the release storage secrets mid-recovery wedges remediation (`missing target release for rollback`; the `helmrelease-stuck` skill).

## Operator-CR traps

- **A chart that template-validates its main feature can't be reduced to an installer**: a chart requiring ≥1 enabled collector (`collectors.validate.atLeastOneEnabled`) had no bypass, not even `collectors: {}`. Check `templates/*validations*` and `_helpers.tpl` before planning a "chart only for the operator/CRDs" deployment; if values can't disable the feature, adopt the standalone operator and CRs.
- **Name every chart-generated config reference**: an operator CR with `configMap: {create: false}` and no `name` defaulted to `<cr-name>-config` and silently mounted a stale CM from an old generator. Set the name (`configMap: {create: false, name: <fullname>}`, matching the chart's generated CM).
- **Discovery selectors on chart-wide labels over-match**: a `labelMatchers` on `app.kubernetes.io/instance` matched every pod of the release, and pod-role discovery has no port-name filter, so operator and kube-state-metrics pods were scraped as node-exporter. Match the specific `app.kubernetes.io/name`, and check what else carries a label before trusting a selector.
- **An operator-managed release reusing a flux HelmRelease's name fights the old release storage**: immutable StatefulSet fields (volumeClaimTemplates, selector) reject the diff, remediation rolls back, and versions churn ("upgrade failed; rollback required"). Use a fresh name, or purge `sh.helm.release.v1.<name>.*` and delete the HR first.

## Removing a chart

- **CRDs survive every uninstall**: CRDs in a chart's `crds/` dir are install-only and helm never removes them (`kubectl delete crd` by hand). Vendored-render CRDs under a `prune: true` group kustomization disappear with their files, together with the deployments, webhooks, and certificates, in one reconcile.
- **Deleting a child Kustomization object cascades GC through its inventory even with `prune: false`**: its CRDs go with it, so never delete `cnpg-crds` or the gateway-api child casually. Only removing the CRD files from the child's own resources list orphans the CRDs safely.
- **StatefulSet uninstall leaves PVCs Bound**; the PV drains to Released/Delete on its own once reclaimed.
- **Operator CRs from a partial install** outlive uninstall remediation (Operator adoption above).
