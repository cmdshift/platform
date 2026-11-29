---
name: reconcile-stuck
description: A flux kustomization won't go Ready, or a root reconcile isn't settling. Polling discipline (estimate, cap ~2×, bounded loops with exit codes), diagnose commands, and the observed common causes. Use when flux_wait times out.
---

# Stuck kustomization triage

## Polling discipline

The primary agent delegates waits and reconcile polling to a `general` subagent that returns a short verdict (exit code, stuck kustomization + message).

- `flux_wait` wraps the routine: root reconcile + bounded progress poll + exit 0/1.
- Estimate the settle time, then cap polling at ~2× the estimate: one group ~5 polls (~1m), root reconcile ~2-3m, fresh bootstrap ~10m. The default cap 42 is the rebuild worst case; run `flux_wait 15` interactively. A kustomization pending at ~8 polls is failing, not slow: `describe` it at once.
- Hand-rolled polls are bounded `until` loops that echo progress each iteration and test exit codes or existence (`until ! kubectl get <thing> >/dev/null 2>&1; do ...`), never output: kubectl prints "No resources found" to stdout, so `wc -l` checks never match.
- At the cap, stop polling and diagnose: a stuck loop is a real problem, not slowness.

### Traps

- **`flux_wait` can exit 1 on a transient state**: it treats `Reconciliation in progress` as terminal, and a `wait: true` health-check phase (up to 3m) can hold the poll at the cap while the change is green. Before calling it a timeout: one `describe` (mid-apply or real failure?) and one re-run; `flux get kustomizations` separates slow-but-green from stuck.

## Diagnose

0. **Instant verdict**, no reconcile: `flux_triage` (per-kustomization verdicts + attempted/applied revision lag, HelmRelease verdicts incl. the INTERVENE replay state) or `flux_wait -c` (every not-Ready kustomization with its message). Most diagnoses end here.
1. **Which one, and why**:
   ```
   kubectl -n flux-system get kustomizations              # status column = immediate message
   kubectl -n flux-system describe kustomization <name>   # Ready reason + applied vs attempted revision
   ```
   `dependency 'flux-system/networking' is not ready` means look at *that* kustomization. Attempted revision advancing while applied stalls = the apply/dry-run is failing.
2. **Events**:
   ```
   kubectl -n flux-system get events --sort-by=.lastTimestamp | tail -10
   ```

## Common causes (all observed on this cluster)

- **"field not declared in schema"**: a manifest uses a field the on-cluster CRD lacks; the root dry-run rejects it and the dependency chain wedges. `cr_validate` catches it pre-push. Field detail: `kubectl get crd <crd> -o jsonpath='{.spec.versions[0].schema.openAPIV3Schema.properties.spec.properties.<field>}'`.
- **Admission webhook denied** (`admission webhook ... denied the request: Policy <name> failed`): size the workload or add a scoped PolicyException in `policies-config/`. Quota flavor: an exception-exempt container is still denied by the namespace `ResourceQuota` (`failed quota: compute: must specify limits.*`; quota ignores kyverno exceptions). Fix: a namespace LimitRange with defaults + a reconcile nudge ([adding-a-workload.md](../../../runbooks/local/adding-a-workload.md) §7).
- **Missing dependsOn target**: a deleted or renamed kustomization; the error names it.
- **Health timeout**: `wait: true` + `healthCheckExprs` on a CR that never reports healthy; check the CR's status and its operator's logs. A single transient failure mid-rollout is not a wedge (the terminating old pod counts unavailable in the CR's status replicas; the next reconcile heals it): re-poll before diagnosing.
- **In-flight health wait blocks a fix**: the controller serializes reconciles per object, so a `reconcile.fluxcd.io/requestedAt` annotate can't preempt a health-check wait (up to `spec.timeout`: 3m tree-wide, 2m/5m where set). `flux_unstick <name>`: suspend cancels the in-flight context, resume re-attempts against the current artifact. Still stuck after passes = real failure; `describe` it.
- **Helm release failing underneath** → `helmrelease-stuck` skill.
- **`wait: true` on conditionless CRs** (no status or conditions, e.g. TracingPolicy): the health check polls the full `timeout` per attempt, and a stale discovery cache can keep it failing with `no matches for kind` while the CRD exists. Don't wait on them; the health signal lives elsewhere (agent metrics, `tetra tracingpolicy list`, a dedicated alert).
- **Dependency cycle via release-owned CRDs**: a config kustomization holding CRs whose CRDs another group's operator creates must `dependsOn` that group, never the reverse. Admission-critical exceptions (a PolicyException a release's pods need to be admitted) belong in a group the release doesn't own (`policies-config/`, applied early); in the same group as the dependent CRs they deadlock the chain both ways.
- **Local build fails, flux builds fine**: kustomize-controller auto-generates a kustomization (all YAMLs) for a dir without `kustomization.yaml`, so standalone `kustomize build` / `kubectl kustomize` fails there. Verify with the same engine: `flux build kustomization <name> --path <dir>` ([namespace-migration.md](../../../runbooks/local/namespace-migration.md)).

## After fixing

Reconcile from the root, never the child (children follow the dependency chain):

```
flux reconcile kustomization local --with-source
```

## Full detail

[runbooks/local/reconciliation-stuck.md](../../../runbooks/local/reconciliation-stuck.md). Tools: `flux_triage` (scoreboard), `flux_unstick` (health-wait preemption).
