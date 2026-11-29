---
name: add-workload
description: Checklist before adding any pod/job/deployment — kyverno Deny-mode admission, sizing, quota, security context, hook jobs, CiliumNetworkPolicy, secrets wiring, file placement, PolicyExceptions. Runs in a subagent; the root agent dispatches it, never loads it.
---

# Adding a workload

Kyverno ValidatingPolicies run in Deny mode: non-compliant pods and jobs are rejected. Detail: [runbooks/local/adding-a-workload.md](../../../runbooks/local/adding-a-workload.md).

## 1. Sizing and quota

- **Every container and initContainer** needs cpu/memory requests and limits, sized by evidence (the `resource-sizing` skill).
- **Add a hand-written Off-mode VPA** beside the workload (recipe: autoscaling README); the group's `dependsOn` must reach `autoscaling` (`dependency_audit` checks).
- **PDB**: replicas > 1 get a generated PDB (maxUnavailable: 1) in flux-managed namespaces; `pdb.kyverno.io/skip: "true"` only if the chart ships one. In kube-system the generator silently does nothing (its webhook inherits the kube-system exclusion): write the PDB.
- **Quota**: `ResourceQuota/compute` (`<group>-config/resource-quota.yaml`) caps namespace-sum requests, limits, and pods. Over quota, admission passes but the pod shows StartError/FailedCreate `exceeded quota`: `kubectl -n <ns> describe resourcequota compute`. Bump it in the same change (evidence in the group README).
- **Quota-ordering deadlock**: `<group>-config` depends on the group, so a bump the new pods need lands after them; the group wedges. `kubectl apply` the declared quota manifests mid-rollout: flux adopts the identical spec (no drift, not a live patch). Expect one such apply per adoption needing headroom.

## 2. Security context and shutdown

- **Security context**: pinned image tag (never `:latest` or floating `main`), `runAsNonRoot: true`, `seccompProfile: RuntimeDefault`, capabilities drop `ALL`.
- **`terminationGracePeriodSeconds >= 5`** is enforced by `require-graceful-termination` (unset = 30s passes). For traffic-serving pods set ≈ max in-flight request + shutdown overhead.
- **`preStop` is convention, not policy** (a presence-only rule invites cargo-cult hooks): add `preStop: sleep <grace-readiness-lag>` when the app has no graceful drain.
- **1s system agents** (cilium, cilium-envoy, hubble-relay, tetragon) are PolicyExcepted; don't copy them.

## 3. Helm hook jobs and generated pods

Hooks are admission-checked: render and size them before the first install.

```
helm template <chart> | yq 'select(.kind == "Job")'
```

- **Known-proofed**: cert-manager `startupapicheck.resources` (all-lowercase key), velero `upgradeJobResources`. A hook with no knob gets a HelmRelease postRenderers SMP.
- **Operator-generated pods are checked too** (trivy-operator scan jobs), often silently. Shape them via chart values (`trivyOperator.scanJobPodTemplatePodSecurityContext`). Set `runAsUser` when the image declares `USER root` or no USER; `runAsNonRoot` alone fails the kubelet image-USER check. PolicyExceptions only for what values can't express (tetragon agent).

## 4. Network policy

Egress is default-deny (except kube-system): each workload needs a CiliumNetworkPolicy in `networking-config/`. Patterns: `kube-apiserver` egress (almost all); intra-namespace peers; a service via `toEndpoints` + `io.kubernetes.pod.namespace: <ns>` + port; companions via `toFQDNs: matchName: <host>.cloud.test` + port.

## 5. Secrets

Payload in `cluster/local/secrets/locals.tf` + an `upload` block in `main.tf`, then an ExternalSecret on `ClusterSecretStore/main` (shape: `backups-config/velero-s3-credentials.external-secret.yaml`). The store's `conditions` must list the namespace.

## 6. Wiring

- **Namespace**: manifest in `namespaces/`, registered in `namespaces/kustomization.yaml` (unregistered = silently skipped; dependents hang on `namespaces "<name>" not found`). Prune is false there on purpose.
- **Placement**: helm release in `<thing>/`, CRs and config in `<thing>-config/`.
- **CR-managed workloads**: resources and securityContext go in the CR spec (`kubectl explain <kind>.spec`), not helm values.
- **Operator-managed CRs**: CEL `healthCheckExprs` on the owning kustomization (`wait: true` ignores `healthChecks`); copy from https://fluxcd.io/flux/cheatsheets/cel-healthchecks/, verify fields against the on-cluster CRD schema.
- **On ctrl** (rare: log agent audit tail): tolerate `node-role.kubernetes.io/control-plane:NoSchedule`; root-owned host-path reads need a capability (`DAC_READ_SEARCH`) in the PolicyException's `policyRefs`. Only direct Talos API consumers (talos-backup's ServiceAccount secret; no toleration, its endpoint is the ctrl apid) go in `kubernetesTalosAPIAccess.allowedKubernetesNamespaces` (`cluster/local/nodes/templates/ctrl.tftpl.yaml`); image pulls aren't gated by it (Talos 1.13: `ImageVerificationConfig`).
- **ctrl.tftpl edits** are machine-config changes (full rebuild).

## 7. Admission rejects something you can't fix

Controllers generating non-compliant pods with no knob get a PolicyException in `policies-config/` (namespace + name prefix, rationale in the group README per `writing-yaml` Comments rules). Workloads you control get fixed, not excepted.

## 8. Verify

- `yaml_lint`, `flux_wait`, `helm_wait -c <ns> <name>`, `policy_report` 0 failures (skips = exceptions; `--clean` for stale reports).
- **Metrics**: a scrape job in the gateway's `prometheus` receiver (`manifests/clusters/local/observability/openobserve-collector-gateway-values.yaml`; `kubernetes_sd` + keep-rules on namespace/instance/name labels and port name; template: `valkey-operator`; no ServiceMonitor CRD), confirmed with `prometheus_query`.
- **Alerts**: a detector JSON in `observability-config/openobserve-sync/alerts/` (kind-suffix rules apply); the CM hash re-triggers the sync Job, which creates it in O2 (create-only, by name). Delivery O2 SMTP → `mailpit`; the stream must exist first (pattern: observability-config README).
