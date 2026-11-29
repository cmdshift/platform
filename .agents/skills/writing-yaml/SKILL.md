---
name: writing-yaml
description: Writing or editing YAML manifests in this repo — file naming (the kind-suffix list), valuesFrom pattern, kustomization registration, comment rules, and the yaml_lint → cr_validate → dry-run gates. Load when writing or editing any .yaml manifest or helm values file.
---

# Writing YAML (manifests)

Scope: `manifests/**` (bases + clusters overlays). Agent scratch goes in `.agents/temp/`, plans in `.agents/temp/plans/`; nothing outside the repo. Cluster state is git-managed, so these rules keep the diff reviewable and the drift zero.

## 1. Everything in files — no live patches

Never fix drift with `kubectl edit` / `talosctl patch` / `docker exec` mutations; change the manifest and reconcile. The one exception is root `Kustomization/local` / `Bucket/main` during a pipeline wedge (the `pipeline-wedged` skill). If a fix needs a rebuild, note the pending rebuild in the tracking issue.

## 2. Manifest conventions

- **File naming**: `<name>.<kind>.yaml` inside groups (`velero.helm-release.yaml`, `observability.namespace.yaml`), `<action>.<kind>.yaml` for policies (`allow-velero-security-contexts.policy-exception.yaml`), and plain `<release>-values.yaml` for helm values (`velero-values.yaml`). Follow the dir's existing pattern; don't invent spellings.
- **Kind suffixes**: the suffix is the exact Kubernetes kind, kebab-cased, as the last dot-segment: `helm-release`, `helm-repository`, `git-repository`, `config-map`, `vertical-pod-autoscaler` (never `vpa`), `cilium-network-policy`, `cilium-clusterwide-network-policy`, `external-secret`, `cluster-secret-store`, `validating-policy`, `generating-policy`, `policy-exception`, `tracing-policy`. Every other kind is its kebab-cased name, spelled as here: `namespace`, `cronjob`, `job`, `service-account`, `role-binding`, `schedule`, `storage-class`, `gateway`, `httproute`, `referencegrant`, `cluster-issuer`, `backup-storage-location`, `pod-disruption-budget`, `cluster-compliance-report`, `bucket`, `kustomization`. Rules: (a) no abbreviations (`vpa`, `cm`, `sa`, `rb`, `ds`). (b) Every manifest carries a kind segment except `<release>-values.yaml` and `kustomization.yaml` (load-bearing for kustomize, never renamed). (c) Singleton config objects take their scope as the name: `policies.resource-quota.yaml`, `logging.limit-range.yaml`.
- **Every new file joins the group's inner `kustomization.yaml` resources list** (auto-discovered dirs excepted): explicit-list dirs silently drop unlisted files from `kubectl kustomize` dry-runs while flux still applies them. `kustomization_audit` FAILs any yaml in a kustomize dir that no scalar in its kustomization references. Values files pass automatically (generator inputs); the one by-name exception is `flux-config/local.kustomization.yaml`, the terraform-applied root Kustomization CR (`manifests/bases/flux/README.md`).
- **valuesFrom pattern**: helm values live in a plain `<release>-values.yaml`, joined to the HelmRelease via `configMapGenerator` + `valuesFrom` (fixed name, `disableNameSuffixHash: true`). **MUST: every values `configMapGenerator` entry carries `labels: reconcile.fluxcd.io/watch: Enabled` under `options:`, next to `disableNameSuffixHash: true`.** The label makes helm-controller react to a values-CM edit within seconds; without it the HR picks the edit up only at its interval (silent staleness). `helm_verify` resolves these refs, so keep the generator name in sync. Charts that validate values schemas (openobserve-collector: `additional properties ... not allowed`) fail the upgrade on an unknown top-level key, so a probe or test key can degrade the HR.
- **YAML style**: match the surrounding files (2-space indent, quoted strings where the value is ambiguous).

## 3. Comments — minimize

Stale comments lie, so **the default is no comment; writing one needs a reason**. Worked examples: [runbooks/local/code-comments.md](../../../runbooks/local/code-comments.md).

1. **Don't add comments by default.** Delete-test: would a future reader lose information they couldn't rebuild from the value, the chart docs, or git history? Narration, restated config, and section banners never pass.
2. **Max 3 lines.** The story lives in the **group `README.md`** (`bases/<group>/README.md`, one home per group wherever the values sit), with at most a short pointer at the value.
3. **Do comment environment-specific values**: anything that exists only because this cluster runs Talos-in-Docker. Use the exact markers `# remove in the cloud` / `# true in the cloud` at the value; a new marker obligates a `manifests/clusters/cloud/notes.md` entry. Never repurpose the markers for ordinary rationale.
4. **No issue refs in comments**: chart bugs, upstream landmines, and workarounds are explained as facts in the nearest README. `cmdshift/platform#N` refs live only in CHANGELOG, commits, PRs, and issues.
5. **Sizing evidence lives in the group README** (the component's `### Sizing`; the `resource-sizing` skill owns the convention): observed number + derivation next to the sizing decision, never at the value.
6. **Stale comments are worse than none**: changing a value means updating or deleting its comment in the same change.

## 4. Verification gates

Run in order before pushing anything through the pipeline (the `platform-workflow` skill owns the full loop):

1. `yaml_lint` + `kustomization_audit` + `dependency_audit`: parse, registration, and the `dependsOn` graph (a new CR kind, cross-group reference, or pod-running group needs its edge).
2. `cr_validate`: CRD-backed objects against the on-cluster schema. Undeclared fields fail the root dry-run and wedge the whole dependency chain.
3. `--dry-run` (`kubectl apply --dry-run=server` / `helm_verify` / `dryrun_check`) on new or updated YAML before the sync container picks it up.
