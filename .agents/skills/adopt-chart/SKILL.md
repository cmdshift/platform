---
name: adopt-chart
description: Adopting or upgrading a helm chart — 1MB release-secret cap (measure, don't estimate), CRD splits, hook-job sizing, image-registry mapping to pull-through cache, patching what values can't express. Runs in a subagent; the root agent dispatches it, never loads it.
---

# Adopting a chart

Detail: [runbooks/local/adopting-a-chart.md](../../../runbooks/local/adopting-a-chart.md); pin re-inventory: [dependency-inventory.md](../../../runbooks/local/dependency-inventory.md).

## 0. Import, pin, lockstep

```
helm repo add <name> <url> && helm repo update   # name it after its future sources/ HelmRepository
helm search repo <name>/ --versions               # pin an exact version, never floating
helm show values <name>/<chart>                   # real values surface; helm template renders
```

- **Two-place pins bump in lockstep**: `var.cilium_chart_version` (`cluster/local/bootstrap/`) ↔ `bases/networking/cilium.helm-release.yaml`. Flux converges to the HelmRelease pin, so a one-sided bump lands on whichever pin lags.
- **`helm_verify` index verdicts**: `FAIL: <name> — helm repo add/update … failed` = fetch failed, re-run; `version X not in <repo> index` after a good fetch = wrong pin (plain `helm template --version` silently renders the closest version). `v` prefixes are normalized.

## 1. The 1MB release-secret cap

`sh.helm.release.*` Secrets cap at 1MB (`data: Too long: may not be more than 1048576 bytes`). Measure before the HelmRelease exists; gzip estimates lie:

```
helm template <release> <chart> -f .agents/temp/values.yaml | wc -c
```

Too big → pick a strategy:

- **Separate CRD chart** (`prometheus-operator-crds` pattern).
- **CRDs in the chart's `crds/` dir** never enter the secret; set `install.crds: Create` / `upgrade.crds: CreateReplace` (flux defaults to create-only).
- **CRDs rendered from `templates/`**: the chart's own skip knob plus a `crds`-group child Kustomization (`prune: false`) building upstream `config/crd` at a tag in lockstep with the chart. `install.crds: Skip` does not help (it governs only `crds/`). The build must have no `../` refs; diff it against the chart's CRDs.
- **Vendor rendered CRDs** into `manifests/bases/crds/` (a regen step on every bump).
- **Raw manifests via kustomization** (`bundle.yaml`): no secret at all.

**Generated ConfigMaps cap at ~256KB in the kustomize-controller dry-run** (not the 1MiB data limit): split configMapGenerator entries; `dryrun_check` names the failing object.

## 2. Admission compliance

- **Hook Jobs are kyverno-checked, install AND uninstall**: `helm template <chart> | yq 'select(.kind == "Job")'`; size every hook before first install. A denied pre-delete hook wedges the HR in `uninstalling` (the `helmrelease-stuck` skill).
- **No values knob for a container's resources/securityContext**: HelmRelease `postRenderers` SMP on the named container; verify the post-render locally (an SMP matching nothing reproduces the denial). securityContext may still flow via values when resources don't.
- **Images with no USER directive** fail `runAsNonRoot` without an explicit `runAsUser`: check `docker inspect <img> --format '{{.Config.User}}'` first.
- **Render the pinned released chart** from the index (git templates differ).
- **No floating image tags** (per-commit tags or digests); prefer chart values over patches when exposed.

## 3. Patching what values can't express

- **SMPs merge `containers` by name**: a wrong name silently adds a container.
- **`ClusterRole.rules` is atomic**: an SMP replaces it; append with JSON6902 (`op: add, path: /rules/-`).
- **Chartless kustomize-overlay operators** (vendored render, namespace-transformer gaps): the runbook's "Operator adoption".

## 4. Verify before pushing

- `helm_verify [path] [release]` renders the exact values flux ships; eyeball hooks and securityContext placement.
- **Schema-less charts silently drop unknown values keys and `flags` entries**: find what you set in the render; check flag names against the image's `--help`.
- **`cr_validate` new CRs** and check new fields against the on-cluster CRD schema (undeclared fields wedge the root dry-run).

## Traps

- **Unmapped image registry = hard pull failure** (wildcard mirror, `skipFallback: true`): override to a mapped upstream with identical content (kyverno → `global.image.registry: ghcr.io`; `bases/policies-config/README.md`). Map: [cluster-rebuild.md](../../../runbooks/local/cluster-rebuild.md).
- **`not found` on a fresh tag**: check the registry's real tag list (versioned tags may live on one registry only, with or without `v`).
- **Upstream tags can be silently re-pushed**: a release-notes SBOM digest can be the vulnerable build. Trust the mirror-served digest and pod `imageID`, never the SBOM (ritual: [datastores README](../../../manifests/bases/datastores/README.md)).
- **A CVE fix riding a base-image rebuild dates from the base bump**, not the version tag: verify the image's apk-db (`/lib/apk/db/installed`), since SBOMs can hide base packages (flux SBOMs are Go-only). Precedents: flux and scanning READMEs.
- **Image-tag overrides are temporary exceptions** (chart bumps preferred): add one only with a named removal condition at the value (`manifests/README.md`).
- **Charts that `lookup` their own CRDs at render** fail install until the CRDs exist (helm-controller renders without API discovery).
- **An operator-managed release reusing a HelmRelease's name fights the old storage** ("upgrade failed; rollback required"): use a fresh name or purge `sh.helm.release.v1.<name>.*` + the HR ([Operator-CR traps](../../../runbooks/local/adopting-a-chart.md)).
- **Uninstall leaves residue** (CRDs, operator CRs, PVCs): [Removing a chart](../../../runbooks/local/adopting-a-chart.md#removing-a-chart).
- **Rarer shapes** (feature-validated charts, nameless config refs, over-matching discovery labels, Bitnami sources): runbook "Operator-CR traps" and import section.
