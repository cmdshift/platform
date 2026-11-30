# namespaces

The flux-managed Namespace manifests: every namespace except `flux-system` (owned by the flux2 HelmRelease) and `kube-system` (cluster-owned).

## namespaces

### Traps

- **Unlisted namespaces are inert**: the dir takes an explicit `resources:` list, and an unlisted `*.namespace.yaml` is silently not applied (`kustomization_audit` catches it).

### Facts

- **`prune: false`** on the group's Kustomization CR: dropping a namespace file never deletes the namespace and its contents.
- **`policies` carries no PSS labels**: kyverno's controllers run on the pod network with no host access ([policies README](../policies/README.md) `## kyverno`), and the unlabeled namespace takes the kubelet's default PSS level (enforce `privileged`), so nothing needs a label or a deviation.
- **`security` is PSS `privileged`**: the tetragon agent DaemonSet is privileged by design (eBPF, hostNetwork, hostPath `/proc`, `/sys/fs/bpf`, `/sys/kernel/tracing`); the kyverno deviation is `allow-tetragon-security-contexts` ([policies-config](../policies-config/README.md) `## policy-exceptions`).
- **`scanning` is PSS `privileged`**: trivy scan pods run non-root 65534 via `scanJobPodTemplate*`, but the chart also renders admission-controller-mutating scaffolding that predates the hardening pass. Revisit `restricted` when the chart's job template is audited end to end; kyverno deviations are scoped by `allow-trivy-scan-jobs` ([scanning](../scanning/README.md)).
