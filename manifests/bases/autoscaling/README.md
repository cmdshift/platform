# autoscaling

The VPA recommender (fairwinds `vpa` chart 5.0.1, installs into kube-system) — the evidence side of the sizing stack (`vpa_recs`; the usage side is metrics-server in [observability](../observability/README.md)). No `-config` group: the VPA objects live in each workload group's `-config` dir.

## Why its own group

The `VerticalPodAutoscaler` CRDs ship with this release, and VPA objects live in nearly every group — including the early ones (`security-config`, `secrets-config`, `certificates-config`). While the release sat in `observability`, those groups' dry-runs failed with `no matches for kind VerticalPodAutoscaler` on a fresh bootstrap, and `observability` itself depended on them (through `networking` → `certificates-config` and `secrets-config`): a dependency cycle that wedged the one-shot rebuild (cmdshift/platform#266, cmdshift/platform#267). As its own group it depends only on `sources` + `security`, so it lands right after tetragon and before `security-config`.

- **`dependsOn: security`, not `security-config`**: `security-config` carries the tetragon VPAs, so it must follow this group — the recommender pod starts after the tetragon agents (pod-filter visible) but ahead of the TracingPolicies. `dependency_audit` enforces exactly this shape.
- **metrics-server stays in `observability`**: it scrapes kubelets over TLS, which needs the kubelet-serving CSRs approved by kubelet-csr-approver (`certificates`) — moving it this early would hang the group's health check and with it the whole tree. The recommender polls the metrics API each loop and goes Ready before metrics-server exists (validated on a fresh rebuild).
- A new group rendering VPAs needs this group in its transitive `dependsOn` — `dependency_audit` FAILs otherwise.

## Values decisions

| value | why | ref |
|---|---|---|
| `updater`/`admissionController` disabled | recommendation mode only — VPA never mutates pods or injects webhooks, so manifests stay authoritative and recommendations are pure evidence | cmdshift/platform#62 |
| recommender floors 2m CPU / 10MB | chart defaults clamp recommendations UP to 15m CPU / 100Mi — lowered so this cluster's small pods get honest numbers; recommender 48Mi request (12h max 37Mi — old 128Mi was 3.4× peak), 200m limit (16% of CFS periods throttled — bursty recommend loops) | cmdshift/platform#62 |
| `install.crds: Create` / `upgrade.crds: CreateReplace` | the CRDs ship in the chart's `crds/` dir — install-only, never in the release secret (1MB cap) | cmdshift/platform#62 |
| HelmRelease + values CM in kube-system | cluster plumbing; grouped by domain, not namespace (the namespace-convention exception) | — |

## VPA objects

- All VPAs are **Off mode** — recommendations only, never mutation (cmdshift/platform#62). Never run `helm test` on the vpa release — the chart renders three resource-less hook pods with no values knob; kyverno would deny them.
- Off-mode VPAs are hand-maintained (goldilocks removed) and coverage is **complete for every workload controller outside kube-system/flux-system** (cmdshift/platform#186 — the `vpa_recs` gap footer counts 0): a new workload gets one in its group manifest, `<controller>.vertical-pod-autoscaler.yaml` in the group's `-config` dir. kube-system/flux-system stay excluded **by design** — chart-pinned system plumbing, so the calibration table has no cilium/coredns rows there (cloud implication in [clusters/cloud/notes.md](../../clusters/cloud/notes.md)).
- VPA `targetRef` supports pod controllers only — no VPAs for CronJobs/Jobs (the recommender never emits for them; hook/job sizing stays on convention minimums).

Cloud: ports as-is, including the lowered recommendation floors ([clusters/cloud/notes.md](../../clusters/cloud/notes.md)).
