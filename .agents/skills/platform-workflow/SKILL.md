---
name: platform-workflow
description: The manifest-change loop — pre-reconcile checks, sync_wait, flux_wait, verification, docs gate. Use before reconciling ANY manifest change.
---

# Making a manifest change

## 0. Before editing

- **Branch**: `git branch --show-current` is `feat/<topic>` or `fix/<topic>`, never `main` — create it first.
- **Rationale first**: grep `^## <component>` in the nearest README; read it plus `## <group>`. Odd config is explained there or at the value.
- **Comments** follow the `writing-yaml` Comments rules.
- **No live patches** (`kubectl edit`, `talosctl patch`, `docker exec` mutations): change the manifest or template and reconcile — the exception is the root `Kustomization/local` / `Bucket/main` in a pipeline wedge. Note a needed rebuild in the tracking issue.
- **Landing a manifest edit starts the reconcile countdown — there is no "apply later".** The sync container re-mirrors `manifests/` every ~5s and flux reconciles on its own intervals, so a cluster-affecting bump (image/tag/chart upgrades, config rolls) applies with no executor command. Never land one in a protected window (backup/maintenance) — the guard belongs at landing time.

## 1. Pre-reconcile checks

```
yaml_lint            # parse-check all YAML
kustomization_audit  # every yaml in a kustomize dir is registered
dependency_audit     # dependsOn graph: CRD providers, cross-group refs, tetragon gate, cycles
helm_verify [dir]    # render HelmReleases with shipped values (dir: manifests/clusters/local/<group>)
cr_validate          # CRs vs on-cluster CRD schemas (server dry-run)
dryrun_check <path>  # build + per-object server dry-run of a group
```

### Traps

- **Unregistered yaml silently never deploys** (values files and root `local.kustomization.yaml` are exempt).
- **A missing `dependsOn` edge wedges only the next rebuild**: run `dependency_audit` (offline, ~3s) for a new group, CR kind, cross-group ref, or `dependsOn` edit.
- **`dryrun_check` gates a group**: apply stops at the first failure; it lists every failing object (CM last-applied over ~256KB, kyverno denials, strict-decode), FAILs unresolved `${VAR}` (`postBuild.substitute`) — tokenized groups (CNPs, talos-backup) use it, not raw `cr_validate` (cilium's FQDN regex rejects `${...}`).
- **Schema-less charts accept values-key typos** (`helm_verify` catches template errors only): check surprise diffs against the chart's `values.yaml`.
- **`cr_validate` every new or changed CR**: one undeclared field fails the group's dry-run at every `retryInterval`. Schema-less CRDs (`x-kubernetes-preserve-unknown-fields`) validate clean and the operator drops a wrong field — check names against the chart values it maps and verify the rendered object (`kubectl get sts -o jsonpath='{.spec.template.metadata.labels}'`).

## 2. Converge the bucket, then reconcile

The primary agent delegates these waits to a `general` subagent.

```
sync_wait                          # edits are in the flux bucket
flux reconcile source bucket main  # force the artifact pull when it must land now
flux_wait 15                       # root reconcile --with-source + bounded poll
helm_wait <ns> <name>              # each changed valuesFrom release, after flux_wait
```

- **`flux_wait`**: 0 = green; 1 = a failing group (first real `Ready=False`) or timeout → `reconcile-stuck`; `dependency '...' is not ready` / `revision is not up to date` are normal cascade states. `-c` (also on `helm_wait`) reads state without reconciling.
- **Timing**: group ~1m (~5 polls), full tree ~2-3m, rebuild ~10m (cap 42). Pending at ~8 polls = failing; `describe` it.
- **CR-managed workloads** follow the operator's reconcile; force: `flux reconcile kustomization <group>-config --with-source`.
- **Edits never reach the cluster** → `pipeline-wedged`.

### Traps

- **`sync_wait` proves bucket parity, not artifact freshness**: source-controller pulls every 5m, so both waits pass on the old artifact (only symptom: unchanged live state); force the pull between them.
- **The bucket sync can undo mid-recovery cleanup** (wedged-release secrets, hook jobs): while iterating, set `Kustomization/local`'s `interval` long or annotation-reconcile per step.
- **valuesFrom: `flux_wait`, then `helm_wait`**: `flux_wait` gates only applying `ConfigMap/<release>-values`; `helm_wait` alone renders the old CM and goes Ready without the values (the watch-label mechanism: [observability README](../../../manifests/bases/observability/README.md); `request_audit` shows old requests).
- **Confirm the HR moved**: `status.lastAttemptedConfigDigest` changes; frozen = CM lacks the watch label → `helmrelease-stuck`.
- **`helm_wait` exits fast on a terminal release** (exhausted retries replay the cached failure).

## 3. Final checks

```
flux_triage    # revision lag + HR verdicts: every release True; INTERVENE = act
policy_report  # 0 failures (skips = PolicyExceptions); lists stale reports
```

Scrape-path change (collector, metric toggles): `metrics_summary -t` (up-targets per `service_name` + total, via `prometheus_query`). Empty, a missing family, or a per-replica count under node count (cilium-agent, kubelet) = regression.

## 4. Docs gate, then stop

- **Docs in the same branch**: stale docs are updated before commit/PR per the AGENTS.md Docs map (`docs-sweep`): `CHANGELOG.md` one line with `cmdshift/platform#N`; READMEs, runbooks, skills (this one too) as facts; a changed helper's `--help` + `tools/bin/README.md` row; follow-ups as issues (`file-issue`). A landmine hit is documentation.
- **Gate**: `agent_lint <touched doc paths>` exits 0.
- **The human commits**: propose the commit (message + split), stop until the human reviews the diff and explicitly approves (a pre-review go-ahead isn't), then `making-a-commit`, `opening-a-pull-request`.

## Full detail

[reconciliation-stuck.md](../../../runbooks/local/reconciliation-stuck.md), [pipeline-wedged.md](../../../runbooks/local/pipeline-wedged.md).
