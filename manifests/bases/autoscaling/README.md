# autoscaling

The VPA recommender (fairwinds `vpa` chart, installs into kube-system): the evidence side of the sizing stack (`vpa_recs`; the usage side is metrics-server in [observability](../observability/README.md)). No `-config` group: the VPA objects live in each workload group's `-config` dir.

## autoscaling

### Traps

- **A group rendering VPAs needs this group in its transitive `dependsOn`**: the `VerticalPodAutoscaler` CRDs ship with this release. Without the edge a fresh bootstrap fails that group's dry-run with `no matches for kind VerticalPodAutoscaler`; `dependency_audit` FAILs the missing edge.
- **`dependsOn: security`, not `security-config`**: `security-config` carries the tetragon VPAs, so it must follow this group. The recommender starts after the tetragon agents (pod-filter visible) and ahead of the TracingPolicies; `dependency_audit` enforces the shape.

### Facts

- **Why its own early group**: VPA objects live in nearly every group, including the early `security-config`, `secrets-config`, and `certificates-config`. Placed in `observability`, the release forms a dependency cycle (observability → networking → certificates-config / secrets-config → VPA CRDs) that wedges the one-shot rebuild. Here it depends only on `sources` + `security` and lands right before `security-config`.
- **metrics-server stays in `observability`**: it scrapes kubelets over TLS, which needs the kubelet-serving CSRs approved by kubelet-csr-approver (`certificates`); this early it would hang its health check and the whole tree. The recommender polls the metrics API each loop and goes Ready before metrics-server exists.
- **Namespace**: HelmRelease + values CM in kube-system (cluster plumbing, grouped by domain, not namespace).
- **Cloud**: ports as-is, including the lowered floors ([clusters/cloud/notes.md](../../clusters/cloud/notes.md)).

## vpa

### Traps

- **Never run `helm test` on the vpa release**: the chart renders three resource-less hook pods with no values knob, and kyverno denies them.

### Facts

- **Recommendation mode only**: `updater` and `admissionController` are disabled, so VPA never mutates pods or injects webhooks. Manifests stay authoritative, and recommendations are pure evidence.
- **Recommendation floors 2m CPU / 10MB** (`pod-recommendation-min-cpu-millicores`, `pod-recommendation-min-memory-mb`): chart defaults clamp recommendations up to 15m / 100Mi, which hides this cluster's small pods.
- **CRDs** ship in the chart's `crds/` dir (never in the release secret): `install.crds: Create` / `upgrade.crds: CreateReplace`.

### Sizing

- Recommender: 48Mi request (12h max 37Mi), 72Mi limit; 200m CPU limit (16% of CFS periods throttled; bursty recommend loops).

## vertical-pod-autoscalers

### Traps

- **No VPAs for CronJobs or Jobs**: VPA `targetRef` supports pod controllers only and the recommender never emits for them; hook and job sizing stays on convention minimums (the `resource-sizing` skill).

### Facts

- **Recipe**: every new workload controller gets a hand-written `<controller>.vertical-pod-autoscaler.yaml` in its group's `-config` dir, listed in that dir's `kustomization.yaml`: `apiVersion: autoscaling.k8s.io/v1`, `targetRef` the Deployment/StatefulSet/DaemonSet, `updatePolicy.updateMode: "Off"`.
- **Coverage is complete** for every workload controller outside kube-system and flux-system (`vpa_recs` gap footer: 0). kube-system and flux-system are excluded by design (chart-pinned system plumbing), so the calibration evidence has no cilium or coredns rows (cloud implication in the cloud notes).
