---
name: adopt-chart
description: Adopting or upgrading a helm chart — 1MB release-secret cap, CRD splits, hook-job sizing, image-registry mapping to pull-through cache, patching what values can't express, admission/network/deny-list mapping. Runs in a subagent; the root agent dispatches it, never loads it.
---

# Adopting a chart

Detail: [runbooks/local/adopting-a-chart.md](../../../runbooks/local/adopting-a-chart.md); pin re-inventory: [dependency-inventory.md](../../../runbooks/local/dependency-inventory.md).

## 0. Import, pin, lockstep

```
helm repo add <name> <url> && helm repo update   # name it after its future sources/ HelmRepository
helm search repo <name>/ --versions               # pin an exact version, never floating
helm show values <name>/<chart>                   # real values surface; helm template renders
```

- **Two-place pins bump in lockstep**: `var.cilium_chart_version` (`cluster/local/bootstrap/`) ↔ `bases/networking/cilium.helm-release.yaml`; flux converges to the HR pin, so a one-sided bump lands on the lagging one.
- **`helm_verify` index verdicts**: fetch failure FAILs, re-run; `version X not in <repo> index` after a good fetch = wrong pin (plain `helm template --version` renders the closest version). `v` prefixes normalize.

## 1. The 1MB release-secret cap

`sh.helm.release.*` Secrets cap at 1MB; measure before the HR exists, gzip estimates lie:

```
helm template <release> <chart> -f .agents/temp/values.yaml | wc -c
```

Too big → pick a strategy:

- **Separate CRD chart** (`prometheus-operator-crds` pattern).
- **CRDs in the chart's `crds/` dir** never enter the secret; set `install.crds: Create` / `upgrade.crds: CreateReplace` (flux defaults to create-only).
- **CRDs rendered from `templates/`**: the chart's own skip knob plus a `crds`-group child Kustomization (`prune: false`) building upstream `config/crd` at a tag in lockstep with the chart. `install.crds: Skip` does not help (it governs only `crds/`). Build checks: runbook "Operator adoption".
- **Vendor rendered CRDs** into `manifests/bases/crds/` (a regen step on every bump).
- **Raw manifests via kustomization** (`bundle.yaml`): no secret at all.

**Generated ConfigMaps cap at ~256KB in the kustomize dry-run** (not the 1MiB data limit): split configMapGenerator entries; `dryrun_check` names the failing object.

## 2. Admission, network, runtime surfaces

- **Hook Jobs are kyverno-checked, install AND uninstall**: `helm template <chart> | yq 'select(.kind == "Job")'`; size every hook pre-install (a denied pre-delete hook wedges the HR in `uninstalling`).
- **Map every rendered pod to its surfaces** (controllers, operator-generated pods, hook/maintenance Jobs): CNP egress (the `add-workload` skill §4); PolicyExceptions (secondary pods are admission-checked too); exec-deny-list scope (chart labels aren't guaranteed — a missing instance label = the selector silently misses; shell-entrypoint chains can't be deny-listed; [security-config README](../../../manifests/bases/security-config/README.md)).
- **No values knob for resources/securityContext**: HelmRelease `postRenderers` SMP on the named container; verify the post-render locally (an SMP matching nothing reproduces the denial); securityContext may still flow via values when resources don't.
- **No-USER images** fail `runAsNonRoot` without an explicit `runAsUser`: check `docker inspect <img> --format '{{.Config.User}}'` first.
- **Render the pinned released chart** from the index (git templates differ).
- **No floating image tags** (per-commit tags or digests); prefer chart values over patches when exposed.

## 3. Patching what values can't express

- **SMPs merge `containers` by name**: a wrong name silently adds a container.
- **`ClusterRole.rules` is atomic**: an SMP replaces it; append with JSON6902 (`op: add, path: /rules/-`).
- **Chartless kustomize-overlay operators** (vendored render, namespace-transformer gaps): the runbook's "Operator adoption".

## 4. Verify before pushing

- `helm_verify [path] [release]` renders exactly what flux ships; eyeball hooks and securityContext placement.
- **Schema-less charts silently drop unknown values keys and `flags` entries**: find what you set in the render; check flag names against the image's `--help`.
- **`cr_validate` new CRs** and check new fields against the on-cluster CRD schema (undeclared fields wedge the root dry-run).

## Traps

- **Unmapped image registry = hard pull failure** (wildcard mirror, `skipFallback: true`): override to a mapped upstream with identical content. Map: [cluster-rebuild.md](../../../runbooks/local/cluster-rebuild.md).
- **`not found` on a fresh tag**: check the registry's real tag list (versioned tags may live on one registry only, with or without `v`).
- **Upstream tags can be silently re-pushed**: trust the mirror-served digest and pod `imageID`, never the release-notes SBOM (ritual: [datastores README](../../../manifests/bases/datastores/README.md)).
- **A CVE fix riding a base-image rebuild dates from the base bump**, not the version tag: verify the image's apk-db (`/lib/apk/db/installed`), since SBOMs can hide base packages (flux SBOMs are Go-only).
- **Image-tag overrides are temporary exceptions** (chart bumps preferred): add one only with a named removal condition at the value (`manifests/README.md`).
- **Charts that `lookup` their own CRDs at render** fail install until the CRDs exist (helm-controller renders without API discovery).
- **An operator-managed release reusing a HelmRelease's name fights the old storage**: use a fresh name or purge `sh.helm.release.v1.<name>.*` + the HR ([Operator-CR traps](../../../runbooks/local/adopting-a-chart.md)).
- **Uninstall leaves residue** (CRDs, operator CRs, PVCs): [Removing a chart](../../../runbooks/local/adopting-a-chart.md#removing-a-chart).
- **Rarer shapes** (feature-validated charts, nameless config refs, over-matching discovery labels, Bitnami sources): runbook "Operator-CR traps" + import section.
