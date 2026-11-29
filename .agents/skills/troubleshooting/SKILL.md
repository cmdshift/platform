---
name: troubleshooting
description: Something broke, behaves unexpectedly, or a change isn't landing — start here before deep-diving. Grep the nearest README's component section first, then route to the specific skill (pipeline-wedged, reconcile-stuck, helmrelease-stuck, crashloop-investigation, observability).
---

# Troubleshooting: route before you dig

## 1. Grep the nearest README first

Chart traps, per-group decisions, and pipeline mechanics live with the thing they describe. Before diagnosing, grep `^## <component>` in the README nearest the area and read that section (its `### Traps` first) plus the `## <group>` section, not the whole file:

- `manifests/bases/<group>/README.md`: the group's chart landmines (kyverno, cilium, velero, openobserve/otel-collector, cert-manager, local-path, …)
- `manifests/bases/flux/README.md`: flux API traps, the pipeline's own objects, propagation mechanics
- `cluster/local/README.md` (and each module's README): terraform/docker traps (kubeconfig endpoint, bootstrap pins, stale published ports)
- `manifests/README.md`: cross-cutting conventions + the hardening-deviations baseline

Most live landmines are already written down with their fingerprints, so the README often answers the question without a diagnostic round.

## 2. Route to the specific skill

- **Manifest edits not reaching the cluster** (workloads run, nothing applies) → `pipeline-wedged`.
- **Edits converge (`sync_wait` green) but the cluster keeps running old config** → `pipeline-wedged`. Check the companions first (`docker ps`): the `load` LB (container `cloud-test`) serving s3.cloud.test can OOM silently under S3 traffic.
- **A flux Kustomization won't go Ready / `flux_wait` timed out** → `reconcile-stuck`.
- **A Kustomization stuck behind an in-flight health-check wait** (annotate does nothing) → `reconcile-stuck` → `flux_unstick`.
- **A HelmRelease failing or stuck, or values that "didn't land"** → `helmrelease-stuck`. Check the values CM's `reconcile.fluxcd.io/watch: Enabled` label first; a frozen `lastAttemptedConfigDigest` on an unlabeled or legacy CM routes here.
- **Pods crashlooping / OOMKilled / exiting silently** → `crashloop-investigation`.
- **Workloads missing VulnerabilityReports, or a slow trivy-operator re-scan after a bump** → `manifests/bases/scanning/README.md` scan-queue mechanics (no dedicated skill): the 24h TTL flood is expected, and the startup-sync restart recovers silently skipped scans.
- **Need metrics, logs, or alert-delivery evidence** → `observability`.
- **Terraform plan shows unexpected replacements on untouched resources** → `terraform-churn`.

`crashloop-investigation` and `observability` run in a subagent that loads the skill (AGENTS.md → Delegation); so do long waits and reconcile polling.

## 3. First diagnostics

```
pod_status                 # pod table with restarts/exit codes — crashloop triage
policy_report              # admission verdicts; failures > 0 = denials in play
flux_triage                # scoreboard: verdicts + revision lag, INTERVENE = act
flux_wait -c               # instant no-reconcile verdict on the tree
helm_wait -c <ns> <name>   # instant verdict on one HelmRelease
kubectl get events -A --sort-by=.lastTimestamp | tail -30
```

Observability evidence (`prometheus_query`, `log_query`, `exec_inventory`, `mailpit`, `tetra`) comes through the `observability` skill. Both query tools talk to OpenObserve: metrics through its PromQL-compatible API, logs through its `_search` SQL API.

**Bound every wait**: estimate it, cap the poll at ~2× the estimate, and fail fast on early errors (StartError, admission denial, failed mounts at t=10s) instead of waiting out a timeout. Use the bounded helpers (`flux_wait`/`helm_wait`/`velero_wait`/`sync_wait`/`bench`); never sleep loops or blind polls.

## 4. Write-back rule

A landmine that cost a debugging round is written to the **nearest README** in the same session, as a trap (rule + short reason, no ref) in the owning `## <component>` section's `### Traps`: that is where the next operator looks first (step 1). Replace or merge an existing trap instead of appending. Skills keep trap lists for their own trigger; the README holds the per-group trap. The `docs-sweep` skill dispatches the write-up if the session shouldn't block.
