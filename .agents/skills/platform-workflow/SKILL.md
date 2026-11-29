---
name: platform-workflow
description: The loop for changing platform manifests — pre-reconcile checks (yaml_lint, helm_verify), sync_wait bucket convergence, flux_wait reconcile, post-change verification, docs gate before commit/PR. Use before reconciling ANY manifest change.
---

# Making a manifest change

## 0. Before editing

- **Branch**: `git branch --show-current` is `feat/<topic>` or `fix/<topic>`, never `main`; create it before the first edit.
- **Rationale first**: grep `^## <component>` in the nearest README; read it plus `## <group>`. Odd config (`prune: false`, `mirror.sh --remove`) is explained there or at the value.
- **Comments** follow the `writing-yaml` Comments rules.
- **No live patches** (`kubectl edit`, `talosctl patch`, `docker exec` mutations): change the manifest or terraform template and reconcile; the exception is the root `Kustomization/local` / `Bucket/main` in a pipeline wedge. Note a needed rebuild in the tracking issue.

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
- **`dryrun_check` gates a group**: apply stops at the first failure; this lists every failing object (CM last-applied over ~256KB, kyverno denials, strict-decode) and FAILs unresolved `${VAR}` (`postBuild.substitute`), so tokenized groups (CNPs, talos-backup) use it, not raw `cr_validate` (cilium's FQDN regex rejects `${...}`).
- **Schema-less charts accept values-key typos** (`helm_verify` catches template errors only): check surprise diffs against the chart's `values.yaml`.
- **`cr_validate` every new or changed CR** (TracingPolicy, ExternalSecret, CEL health checks): one undeclared field fails the group's dry-run at every `retryInterval`. Schema-less CRDs (`x-kubernetes-preserve-unknown-fields`) validate clean and the operator drops a wrong field: check names against the chart values it maps; verify the rendered object (`kubectl get sts -o jsonpath='{.spec.template.metadata.labels}'`).

## 2. Converge the bucket, then reconcile

The primary agent delegates these waits to a `general` subagent (short verdict back).

```
sync_wait                          # edits are in the flux bucket
flux reconcile source bucket main  # force the artifact pull when it must land now
flux_wait 15                       # root reconcile --with-source + bounded poll
helm_wait <ns> <name>              # each changed valuesFrom release, after flux_wait
```

- **`flux_wait`**: 0 = green; 1 = a failing group (first real `Ready=False`) or timeout → `reconcile-stuck`; `dependency '...' is not ready` / `revision is not up to date` are normal cascade states. `-c` (also `helm_wait -c <ns> <name>`) reads state without reconciling.
- **Timing**: group ~1m (~5 polls), full tree ~2-3m, rebuild ~10m (default cap 42). Pending at ~8 polls = failing; `describe` it.
- **CR-managed workloads** follow the operator's reconcile; force: `flux reconcile kustomization <group>-config --with-source`.
- **Edits never reach the cluster** → `pipeline-wedged`.

### Traps

- **`sync_wait` proves bucket parity, not artifact freshness**: source-controller pulls every 5m, so both waits pass on the old artifact (only symptom: unchanged live state); force the pull between them.
- **The bucket sync can undo mid-recovery cleanup** (a wedged release's secrets, hook jobs): while iterating, set `Kustomization/local`'s `interval` long or annotation-reconcile per step.
- **valuesFrom: `flux_wait`, then `helm_wait`**: values CMs carry `reconcile.fluxcd.io/watch: Enabled` (helm-controller reacts in seconds), but `flux_wait` gates only applying `ConfigMap/<release>-values`; `helm_wait` alone renders the old CM and goes Ready without the values (tell: `request_audit` shows old requests).
- **Confirm the HR moved**: `status.lastAttemptedConfigDigest` changes; frozen = CM lacks the watch label → `helmrelease-stuck`.
- **`helm_wait` exits fast on a terminal release** (exhausted retries replay the cached failure).

## 3. Final checks

```
flux_triage    # revision lag + HR verdicts: every release True; INTERVENE = act
policy_report  # 0 failures (skips = PolicyExceptions); lists stale reports
```

Scrape-path change (collector, metrics toggles): `metrics_summary -t` (up-targets per `service_name` + total, via `prometheus_query`'s O2 forward, no hand-rolled port-forward). Empty, a missing family, or a per-replica count under node count (cilium-agent, kubelet) = regression.

## 4. Docs gate, then stop

- **Docs in the same branch**: not ready to commit or PR until stale docs are updated per the AGENTS.md Docs map (`docs-sweep` skill): `CHANGELOG.md` one line with `cmdshift/platform#N`; READMEs, runbooks, skills (this one too) as facts; a changed helper's `--help` + `tools/bin/README.md` row; follow-ups as issues (`file-issue`). A landmine hit is documentation.
- **Gate**: `agent_lint <touched doc paths>` exits 0.
- **The human commits**: propose the commit (message + split), then stop until the human reviews the diff and explicitly approves (a pre-review go-ahead isn't approval). Then `making-a-commit`, `opening-a-pull-request`.

## Full detail

[reconciliation-stuck.md](../../../runbooks/local/reconciliation-stuck.md), [pipeline-wedged.md](../../../runbooks/local/pipeline-wedged.md), [tools/bin](../../../tools/bin/README.md).
