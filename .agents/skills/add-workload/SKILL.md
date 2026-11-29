---
name: add-workload
description: Checklist for deploying any new workload to the cluster — kyverno Deny-mode admission requirements, sizing, security context, helm hook jobs, CiliumNetworkPolicy patterns, secrets-server wiring, file placement, and PolicyException policy. Use before adding any pod/job/deployment.
---

# Adding a workload

All kyverno ValidatingPolicies run in **Deny** mode — non-compliant pods/jobs are rejected at admission. Everything below is enforced, not advisory.

## 1. Sizing

All containers + initContainers need cpu/memory **requests and limits**. Lean requests, generous CPU limits, memory = evidence not vibes → load the `resource-sizing` skill if unsure (its audits: `memory_audit` / `cpu_audit` / `request_audit` / `vpa_recs`). Part of the evidence is a VPA: add a hand-written Off-mode VPA next to the workload (goldilocks the auto-creator was removed — recipe in the autoscaling README; the group must reach `autoscaling` in its `dependsOn` — `dependency_audit` checks) and the recommender fills in P99-shaped numbers over time.

Multi-replica (replicas > 1)? A PDB (maxUnavailable: 1) is generated for you in flux-managed namespaces — skip via `pdb.kyverno.io/skip: "true"` only if the chart ships its own. In kube-system the generator silently does nothing (CEL-policy webhook inherits the kube-system namespaceSelector exclusion, cmdshift/platform#84) — write an explicit PDB there.

**The target namespace has a `ResourceQuota/compute`** (`<group>-config/resource-quota.yaml`, cmdshift/platform#93) capping namespace-sum requests/limits/pods — your workload's totals must fit, alongside everything already running. A quota-blocked deployment shows as StartError/FailedCreate with `exceeded quota`; if it doesn't fit, bump the quota in the same change (with the sizing evidence recorded in the group README per the comment rules). kyverno admission (below) passes but the pod still won't start — check `kubectl -n <ns> describe resourcequota compute` first.

**Quota-ordering deadlock when the bump is for the new workload itself** (cmdshift/platform#83): the quota lives in `<group>-config`, which `dependsOn: [<group>]` — but the new pods can't schedule under the OLD quota, so flux's dependency order applies the bump AFTER the pods that need it, and the group's kustomization wedges (hit live on an observability adoption: the `compute`/`logging-compute` bumps couldn't land before the pods they created headroom for). Break the cycle out-of-band: `kubectl apply` the declared quota manifests mid-rollout — flux adopts the identical spec, no drift, no live patch (the manifests stay the source of truth). Expect exactly one manual apply per adoption needing quota headroom; see [runbooks/local/adding-a-workload.md](../../../runbooks/local/adding-a-workload.md).

## 2. Security context

- pinned image tag — **never** `:latest` or floating (`main`)
- `runAsNonRoot: true` (pod or container level)
- `seccompProfile: RuntimeDefault`
- capabilities dropped `ALL`

## 2b. Graceful shutdown

- `terminationGracePeriodSeconds >= 5` is **enforced** by `require-graceful-termination` (Deny mode; unset passes — the 30s default). Set it deliberately for anything serving traffic: ≈ max in-flight request duration + shutdown overhead, not the default.
- `preStop` hooks are a **convention, not policy** — kyverno can validate presence only, not effectiveness; a presence-only Deny rule invites cargo-cult hooks. Add a `preStop: sleep <grace-readiness-lag>` hook when the app has no in-pod graceful-drain of its own (or rely on the app's own SIGTERM handling when it has one).
- System agents that deliberately terminate in 1s (cilium, cilium-envoy, hubble-relay, tetragon) are PolicyExcepted — don't copy their values.

## 3. Helm hook jobs

Admission-checked too — render and size them before the first install:

```
helm template <chart> | yq 'select(.kind == "Job")'
```

Known-proofed: cert-manager `startupapicheck.resources` (all-lowercase key!), velero `upgradeJobResources`. The no-knob case: a hook Job that renders zero resources with no values knob — fix with HelmRelease postRenderers SMP on its container (cmdshift/platform#64).

**Operator-GENERATED pods are admission-checked as well** (trivy-operator scan jobs are the live example): an operator that spawns jobs/pods with no resources, no securityContext, or a root-declaring image gets them denied at admission — and the failure is often *silent* (scans just never run). Prefer chart values that shape generated pods (`trivyOperator.scanJobPodTemplatePodSecurityContext` etc.); note `runAsUser` must be set explicitly when the image declares `USER root` **or ships no USER directive at all** — `runAsNonRoot` alone fails the kubelet image-USER check. Reserve PolicyExceptions for what values can't express (tetragon agent).

## 4. Network policy

The cluster runs default-deny egress (except kube-system) — every workload needs a CiliumNetworkPolicy in `networking-config/`. Copy the closest house pattern:

- `kube-apiserver` egress (almost everything needs it)
- intra-namespace for peer traffic
- specific service: `toEndpoints` + `matchLabels: io.kubernetes.pod.namespace: <ns>` + port
- external companions: `toFQDNs: matchName: <host>.cloud.test` + port (e.g. velero's `s3.cloud.test`, external-secrets' `secrets.cloud.test`)

## 5. Secrets

Credentials come from the secrets server: payload in `cluster/local/secrets/locals.tf` + an `upload` block in `main.tf`, then an ExternalSecret referencing `ClusterSecretStore/main` (shape: `backups-config/velero-s3-credentials.external-secret.yaml`). The store's `conditions` list must include your namespace.

## 6. Wiring

- **namespace**: plain manifest in `namespaces/` **and register it in `namespaces/kustomization.yaml`** (explicit resources list — an unregistered file is silently not applied and dependents hang on `namespaces "<name>" not found`); prune is deliberately false there
- **helm release**: `<thing>/`; **CRs/config**: the matching `<thing>-config/`
- **CR-managed workloads** (pods an operator spawns from a CR — e.g. a CNPG `Cluster` or strimzi `Kafka` once the `datastores` operators get instances): resources + securityContext go in the **CR spec** (field names vary per CRD — check `kubectl explain <kind>.spec`), not helm values.
- **operator-managed CRs**: add `healthCheckExprs` (CEL) to the owning kustomization — `wait: true` ignores `healthChecks`; copy expressions from https://fluxcd.io/flux/cheatsheets/cel-healthchecks/ and verify fields against the on-cluster CRD schema
- **scheduling on ctrl** (rare — precedents: the log agent's apiserver audit-log tail, cmdshift/platform#90, and talos-backup, cmdshift/platform#94): the pod needs a `node-role.kubernetes.io/control-plane:NoSchedule` toleration (talos-backup skips this — the SA-secret endpoint is the ctrl node's apid, not the ctrl pod), and any root-owned host-path read needs a capability (e.g. `DAC_READ_SEARCH`) via the PolicyException's `policyRefs`. **The namespace only goes in `kubernetesTalosAPIAccess.allowedKubernetesNamespaces` in `cluster/local/nodes/templates/ctrl.tftpl.yaml` if the pod consumes the Talos API directly** (ServiceAccount-secret consumption, cmdshift/platform#94) — image pulls are NOT gated by that list (Talos 1.13 moved pull verification to `ImageVerificationConfig` signature rules, cmdshift/platform#234). **A ctrl.tftpl edit is a machine-config change = full rebuild** (cmdshift/platform#140)

## 7. When admission rejects something you can't fix

Controllers generating non-compliant pods with no config knobs get a **PolicyException** in `policies-config/` — scoped by namespace + name prefix, with the rationale recorded in the group README (comment rules: the `writing-yaml` skill, Comments section). Don't reach for exceptions for workloads you control — fix the workload.

## 8. Verify

```
yaml_lint
flux_wait
```

Then: helmreleases green (`helm_wait -c <ns> <name>` per release), `policy_report` failures 0 (skips = exceptions; `--clean` for stale reports). If the workload exposes metrics: add a scrape job to the gateway collector's `prometheus` receiver (`manifests/clusters/local/observability/openobserve-collector-gateway-values.yaml` — `kubernetes_sd` + keep-rules on namespace/instance/name labels and port name; the `valkey-operator` job is the template; the ServiceMonitor CRD is not installed), then verify scraping landed via `prometheus_query` (O2-backed, cmdshift/platform#186). If it should alert: add a detector JSON to `observability-config/openobserve-sync/alerts/` (the `writing-yaml` kind-suffix rules apply to the JSON data file) — the alerts CM's hash suffix re-triggers the sync Job, which creates it in O2 on the next sync (create-only, existence-gated by name; cmdshift/platform#206). Delivery is O2 SMTP → mailpit (http://mail.cloud.test, `mailpit`; the detector's stream must exist first — see the stream-manifest pattern in the observability-config README).

## Full detail

[runbooks/local/adding-a-workload.md](../../../runbooks/local/adding-a-workload.md)
