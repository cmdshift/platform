---
name: add-workload
description: Checklist before adding any pod/job/deployment — kyverno Deny-mode admission, sizing, quota, security context, hook jobs, CiliumNetworkPolicy, secrets wiring, file placement, PolicyExceptions, exec deny-list scope. Runs in a subagent; the root agent dispatches it, never loads it.
---

# Adding a workload

Kyverno ValidatingPolicies run in Deny mode: non-compliant pods and jobs are rejected. Detail: [runbooks/local/adding-a-workload.md](../../../runbooks/local/adding-a-workload.md).

## 1. Sizing and quota

- **Every container and initContainer** needs cpu/memory requests and limits, sized by evidence (the `resource-sizing` skill).
- **Add a hand-written Off-mode VPA** beside the workload (recipe: autoscaling README); `dependsOn` must reach `autoscaling` (`dependency_audit` checks).
- **PDB**: replicas > 1 get a generated PDB (maxUnavailable: 1) in flux-managed namespaces; `pdb.kyverno.io/skip: "true"` only if the chart ships one. In kube-system the generator silently does nothing (webhook inherits the exclusion): write the PDB.
- **Quota**: `ResourceQuota/compute` (`<group>-config/resource-quota.yaml`) caps namespace-sum requests, limits, pods. Over quota the pod shows StartError/FailedCreate `exceeded quota` (`kubectl -n <ns> describe resourcequota compute`); bump it in the same change (evidence in the group README).
- **Quota-ordering deadlock**: `<group>-config` depends on the group, so a quota bump the new pods need lands after them and wedges the group. `kubectl apply` the declared quota manifests mid-rollout (flux adopts the identical spec; not a live patch) — expect one per adoption needing headroom.

## 2. Security context and shutdown

- **Security context**: pinned image tag (never `:latest` or floating `main`), `runAsNonRoot: true`, `seccompProfile: RuntimeDefault`, capabilities drop `ALL`.
- **`terminationGracePeriodSeconds >= 5`** is enforced by `require-graceful-termination` (unset = 30s passes). For traffic-serving pods set ≈ max in-flight request + shutdown overhead.
- **`preStop` is convention, not policy** (presence-only rules invite cargo-cult hooks): add `preStop: sleep <grace-readiness-lag>` when the app has no graceful drain.
- **1s system agents** (cilium, cilium-envoy, hubble-relay, tetragon) are PolicyExcepted; don't copy them.

## 3. Helm hook jobs and generated pods

Hooks are admission-checked: render and size them before the first install.

```
helm template <chart> | yq 'select(.kind == "Job")'
```

- **Known-proofed**: cert-manager `startupapicheck.resources` (all-lowercase key), velero `upgradeJobResources`. A hook with no knob gets a HelmRelease postRenderers SMP.
- **Operator-generated pods are checked too** (trivy scan jobs), often silently. Shape via chart values (`trivyOperator.scanJobPodTemplatePodSecurityContext`); set `runAsUser` when the image has `USER root` or no USER (`runAsNonRoot` alone fails the kubelet check). PolicyExceptions only for what values can't express.

## 4. Network policy

Egress is default-deny (except kube-system): each workload needs a CiliumNetworkPolicy in `networking-config/` — patterns: `kube-apiserver` egress (almost all), intra-ns peers, `toEndpoints` services, `toFQDNs` companions (runbook §4).
- **Rules name post-DNAT `targetPort`s** (Service 80 → 8081); gateway-fronted pods need ingress from `reserved:ingress` (the `allow-ingress-proxy-egress` CCNP is load-bearing); both halves of a connection are default-denied ([networking-config README](../../../manifests/bases/networking-config/README.md)).

## 5. Secrets

Payload in `cluster/local/secrets/locals.tf` + an `upload` block in `main.tf`, then an ExternalSecret on `ClusterSecretStore/main` (shape: `backups-config/velero-s3-credentials.external-secret.yaml`). The store's `conditions` must list the namespace.

## 6. Wiring

- **Namespace**: manifest in `namespaces/`, registered in `namespaces/kustomization.yaml` (unregistered = silently skipped; dependents hang on `namespaces "<name>" not found`). Prune is false there on purpose.
- **Placement**: helm release in `<thing>/`, CRs and config in `<thing>-config/`.
- **CR-managed workloads**: resources and securityContext go in the CR spec (`kubectl explain <kind>.spec`), not helm values.
- **Operator-managed CRs**: CEL `healthCheckExprs` on the owning kustomization (`wait: true` ignores `healthChecks`); copy from https://fluxcd.io/flux/cheatsheets/cel-healthchecks/, verify against the on-cluster CRD schema.
- **On ctrl** (rare): tolerate `node-role.kubernetes.io/control-plane:NoSchedule`; root-owned host-path reads need `DAC_READ_SEARCH` in the PolicyException's `policyRefs`. Only direct Talos API consumers go in `kubernetesTalosAPIAccess.allowedKubernetesNamespaces` (`cluster/local/nodes/templates/ctrl.tftpl.yaml`); image pulls aren't gated by it (Talos 1.13). Runbook §6.
- **ctrl.tftpl edits** are machine-config changes (full rebuild).

## 7. Admission and runtime enforcement

Controllers generating non-compliant pods with no knob get a PolicyException in `policies-config/` (namespace + name prefix, rationale in the group README per `writing-yaml` Comments rules). Workloads you control get fixed, not excepted.
- **Exec deny-list**: a release in a deny-listed namespace is in scope only once its label joins the `exec-deny-list-*` selector values (scope table: [security-config README](../../../manifests/bases/security-config/README.md)); shell-entrypoint chains can't be in scope; verify with `tetragon_probe`; binary lists move in lockstep with `deny-shell-entrypoint`.

## 8. Verify

- `yaml_lint`, `flux_wait`, `helm_wait -c <ns> <name>`, `policy_report` 0 failures (skips = exceptions; `--clean` for stale reports).
- **Metrics**: scrape job in the gateway `prometheus` receiver (template `valkey-operator`, no ServiceMonitor CRD), `prometheus_query`-confirmed. **Alerts**: detector JSON in `observability-config/openobserve-sync/alerts/` (create-only by name). Shapes: runbook §8.
