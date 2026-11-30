# policies-config

Config objects for the [policies](../policies/README.md) group: the 13 ValidatingPolicies (Deny mode), the PolicyException registry, the PDB GeneratingPolicy and the explicit kube-system PDBs, the namespace quota, and the kyverno VPAs. The admission requirements and the kyverno values rationale (registry override, logging, scan interval, sizing) are in the policies README.

## policies-config

### Traps

- **This kustomization prunes**: deleting or renaming an exception, policy, or PDB file GCs the object on the next reconcile, so deletions are reviewed in PRs. The tripwire is the background scan: a GC'd PolicyException re-fails its pods, and `policy_report` failures go non-zero within one scan cycle.
- **Admission can lag a PolicyException CEL edit**: the engine may keep evaluating the stale expression after the generator applied it. Verify first (it doesn't always bite), then bump the object's annotation in the manifest to force a re-pick-up (`platform.cmdshift.io/force-reconcile` on `allow-openobserve-collector-host-access`).
- **Widen an exception prefix only during an active dual-release window**: narrowing mid-transition makes the old release fail admission, and every helm rollback too (a rollback re-applies the old manifest against unchanged policies). Drop dead prefixes once the old release is gone.

### Facts

- **Layout**: base objects in `bases/policies-config/`; the local overlay `clusters/local/policies-config/` adds the local-path exceptions (`allow-hostpath-local-path-provisioner`, `allow-local-path-helper-pod`).
- **Exceptions are scoped by namespace plus name prefix or label**, never blanket: each needs a keep/drop decision for the cloud ([cloud notes](../../clusters/cloud/notes.md)).

## validating-policies

### Facts

- **The 13**: `deny-shell-entrypoint`, `disallow-capabilities-strict`, `disallow-host-namespaces`, `disallow-host-path`, `disallow-host-ports`, `disallow-latest`, `disallow-privilege-escalation`, `disallow-privileged`, `disallow-proc-mount`, `require-graceful-termination`, `require-resource-limits`, `require-run-as-nonroot`, `restrict-seccomp-strict` (file `restrict-seccomp-string.validating-policy.yaml`). Requirements: [policies README](../policies/README.md).
- **`deny-shell-entrypoint`** bans shells, interpreters, and net/exec tools as an explicit command or argument in flux-system, policies, secrets, access, backups, certificates, datastores, observability, scanning, security, and storage. In flux-system and policies it is report-only: admission never denies there (the webhook exclusion, [policies README](../policies/README.md) `## kyverno`), violations surface as background-scan PolicyReports, and the kill layer is the tetragon exec deny-list. The list is the tetragon deny-list's, in lockstep.
- **`require-graceful-termination`** floors `terminationGracePeriodSeconds` at 5 (`.orValue(30)`: unset passes). Sub-5s is instant-kill in practice; the 1s system agents (cilium, cilium-envoy, hubble-relay, tetragon) are excepted.

## policy-exceptions

### Facts

- **`allow-cilium-system-components`** (kube-system, prefixes `cilium`, `hubble-relay`): host access, privileges, and `require-graceful-termination`, since the agents terminate in 1s by design (fast node shutdown, no state to drain). hubble-relay needs `startsWith` for its RS-hash-suffixed pods.
- **`allow-kube-system-system-components`** (kube-system, prefixes `kube-apiserver-`, `kube-controller-manager-`, `kube-scheduler-`, `coredns`): the Talos-managed control plane and coredns.
- **`allow-openobserve-collector-host-access`** (observability, prefix `openobserve-collector`): hostPath, non-root, and caps for the filelog + hostmetrics agent DaemonSet. Revisit the caps entry against the running agent.
- **`allow-privileged-system-workloads`** (file `allow-privileged-system-worloads.policy-exception.yaml`): `disallow-privileged` for the `storage` and `backups` namespaces.
- **`allow-tetragon-security-contexts`** (security, prefix `tetragon`): the agent runs privileged with host namespaces and hostPaths (BPF syscall, tracefs, host `/proc`, `/sys/fs/bpf`) and terminates in 1s by design; the prefix covers the generated pods. The operator Deployment is compliant as-is.
- **`allow-trivy-scan-jobs`** (scanning, label `app.kubernetes.io/managed-by: trivy-operator`, because scan Job/pod names are hash-suffixed): `deny-shell-entrypoint` only. The operator generates `/bin/sh -c` wrappers around trivy with no values knob.
- **`allow-velero-security-contexts`** (backups, prefixes `velero`, `node-agent`, plus the `velero.io/pod-volume-backup|restore` labels for data movers with arbitrary names): node-agent needs privileges for node snapshots; data movers hit `require-graceful-termination` because velero hardcodes `TerminationGracePeriodSeconds: 0` with no knob.
- **`allow-hostpath-local-path-provisioner`** (local overlay, storage): `disallow-host-path`.
- **`allow-local-path-helper-pod`** (local overlay, storage, prefix `helper-pod`): caps, non-root, seccomp, and `deny-shell-entrypoint`. The provisioner hardcodes `/bin/sh /script/setup`, so without it every PVC create and delete is denied; the helper is also the storage deny-list's accepted collateral.

## pod-disruption-budgets

### Traps

- **The GeneratingPolicy never sees kube-system** (the webhook exclusion: [policies README](../policies/README.md)). Any multi-replica kube-system workload needs an explicit PDB here.
- **Overlapping PDBs over-restrict evictions** (the most restrictive wins): label a workload whose chart ships its own PDB `pdb.kyverno.io/skip: "true"`.

### Facts

- **Every multi-replica workload has a PDB.** In flux-managed namespaces `auto-pod-disruption-budget-multi-replica` (`policies.kyverno.io/v1` GeneratingPolicy) generates `<name>-auto` (maxUnavailable: 1) for every apps/v1 Deployment/StatefulSet with replicas > 1; `evaluation.generateExisting` covers existing workloads and `synchronize` drift-heals and cleans up on trigger deletion.
- **kube-system**: explicit `coredns.pod-disruption-budget.yaml` (`k8s-app=kube-dns`) and `cilium-operator.pod-disruption-budget.yaml` (`io.cilium/app=operator`), both maxUnavailable: 1. coredns is Talos-bootstrap-owned, so a generate path couldn't own it anyway.
- **maxUnavailable: 1, not minAvailable**: it caps concurrent voluntary evictions at 1 at any replica count; minAvailable: 1 would let a 3-replica database lose 2 at once. The payoff is multi-replica databases (cloudnative-pg in `datastores/`).

## quotas

### Facts

- **`ResourceQuota/compute`** (`policies.resource-quota.yaml`): requests 200m / 1500Mi, limits 8 CPU / 3000Mi, 10 pods.

### Sizing

- kyverno's four controllers: 55m / 534Mi requests, 3500m / 790Mi limits, 4 pods (live `used`). VPA-shaped request sum 516Mi (194 + 105 + 61 + 156) keeps 1500Mi comfortable.
- Surge fit: a reports-controller rollout overlap (2000m limit) reaches 5500m of 8; an admission-controller overlap (208Mi request) reaches 742Mi of 1500Mi. The CPU-limit quota is generous for webhook-storm bursts.

## vertical-pod-autoscalers

### Facts

- One per kyverno controller (admission, background, cleanup, reports), all `updateMode: "Off"`. Policy: [autoscaling README](../autoscaling/README.md).
