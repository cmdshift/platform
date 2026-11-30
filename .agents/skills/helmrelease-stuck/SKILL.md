---
name: helmrelease-stuck
description: A HelmRelease is failing or stuck reconciling. Check kyverno admission rejection first (ReconciliationFailed, not a helm error), then a reconcile → suspend/resume → uninstall escalation ladder. Use when a HelmRelease won't go True.
---

# Stuck HelmRelease escalation

## First: triage, don't guess

`flux_triage [names...]` (read-only): kustomization revision lag + HelmRelease verdicts. **INTERVENE** (RetriesExceeded/Stalled/MissingRollbackTarget) = the release replays its cached error without re-attempting: go to ladder step 2. WAITING/PROGRESSING: leave it alone. The primary agent delegates `helm_wait`/`flux_wait` polling to a `general` subagent (short verdict back).

## First: is it admission?

Under kyverno Deny mode a blocked install shows as a `ReconciliationFailed` event, not a helm error:

```
kubectl get events -n <ns> --sort-by=.lastTimestamp
```

- **`admission webhook ... denied the request: Policy <name> failed`**: the pod or job (helm hook jobs included) violated a policy. Size the workload or add a scoped PolicyException in `policies-config/`; the ladder won't help.
- **Operator-crud denial mid-churn is not a spec error**: "failed to create or update N resources" during cluster churn can be kyverno's CEL/exception re-pick-up lag (the exception is correct; the engine hasn't re-read it). Reconcile the HR and annotation-bump the PolicyException before touching the workload spec.

## Values didn't land

Values generators carry `reconcile.fluxcd.io/watch: Enabled`, so a values-CM edit re-triggers helm-controller within seconds; an HR that ignores one is a landmine. Check the label first:

```
kubectl get cm <release>-values --show-labels
kubectl get hr <name> -o jsonpath='{.status.lastAttemptedConfigDigest}'   # belt-and-braces
```

- **Label missing** = interval-only pickup; add it per the `writing-yaml` rule.
- **The digest hashes the composed values**: a comment-only edit never moves it. Frozen on a real values change (unlabeled or legacy CM) = ladder step 2 then 3 (suspend/uninstall/resume); it moves only on a real re-attempt. `flux_triage` shows the lag.
- **An unhealthy HR holds its kustomization's health gate on the stale revision**: a revert in that state needs `flux reconcile kustomization <name> --with-source` (runbook).

## Escalation ladder

1. **Reconcile** via `helm_wait <ns> <name>` (surfaces the HR failure at once; `-c` reads state without reconciling). Once `remediation.retries` is exhausted, every reconcile replays the cached failure ("terminal error: exceeded maximum retries" in helm-controller logs), even after the blocker is fixed: an instant old error is a replay.
2. **Suspend, then resume** clears Stalled and the retry counters (a fresh install). `requestedAt` bumps don't: after `install.installFailures` (4) the HR is `Stalled`/`RetriesExceeded` and bumps replay. An admission-denied install stuck Stalled comes back `UpgradeSucceeded`.
   ```
   kubectl patch helmrelease <name> -n <ns> --type=merge -p '{"spec":{"suspend":true}}'
   kubectl patch helmrelease <name> -n <ns> --type=merge -p '{"spec":{"suspend":false}}'
   ```
   `flux suspend` / `flux resume` performs the same mutation.
3. **Nuke** (flux re-installs from the HelmRelease spec):
   ```
   kubectl get secrets -n <ns> -l owner=helm
   helm uninstall <release> -n <ns>
   ```

## Release-storage wedge

- **`missing target release for rollback: cannot remediate failed release`**: the `sh.helm.release.*` secrets are gone (deleted by hand, or uninstall remediation removed the rollback target mid-recovery), so remediation fails before helm runs. Confirm the release's resources are gone, `kubectl -n <ns> delete secrets sh.helm.release.v1.<name>.*`, re-reconcile for a fresh install. `helm_wait` appends this fix to its hint.
- **An operator-managed release named like a former flux HelmRelease** upgrades against the stale storage: "upgrade failed; rollback required" fights over immutable StatefulSet fields (volumeClaimTemplates, selector) and version churn. Use a fresh release name for the new CR, or purge the old storage first (the `sh.helm.release.v1.<name>.*` secrets + the old HR).

## Wedged finalizer

- **HR deletion hangs on `finalizers.fluxcd.io`**: the uninstall is stuck (e.g. a `kyverno-scale-to-zero` hook retrying against already-deleted deployments). Clearing the finalizer skips the uninstall: `kubectl patch hr <name> -n <ns> --type=merge -p '{"metadata":{"finalizers":null}}'`. Safe when the rest is namespace-scoped garbage dying with the old namespace (helm-controller never GCs chart CRDs); first check cluster-scoped objects (webhook configs) survive or get recreated.
- **Uninstall wedged on failed uninstall-remediation hooks** ("Could not determine release state"): kyverno denied the chart's pre-delete/add-finalizer hook jobs, so uninstall remediation failed. Suspend the HR → `kubectl -n <ns> delete secrets sh.helm.release.v1.<release>.*` → resume (flux re-installs fresh; repeat as needed). A release left deployed by the hook race: `helm uninstall <release> -n <ns>` finishes it. Root fix: size the hook jobs (`adopt-chart` skill, Admission, network, runtime surfaces).

## Context

Every HelmRelease has `install/upgrade.remediation.retries: 3` and a version-pinned chart. Release manifests persist in `sh.helm.release.*` Secrets capped at 1MB; an install failing with `data: Too long: may not be more than 1048576 bytes` is a chart-adoption problem → `adopt-chart` skill.

## Full detail

[runbooks/local/helmrelease-stuck.md](../../../runbooks/local/helmrelease-stuck.md). `flux_unstick` is the kustomization-side sibling (suspend/resume past an in-flight health-check wait).
