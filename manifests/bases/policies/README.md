# policies

Kyverno, the admission policy engine, plus [policies-config](../policies-config/README.md) (the ValidatingPolicies, the GeneratingPolicy, the PolicyException registry, PDBs). This file holds the admission baseline and the kyverno release; the new-workload checklist is the [adding-a-workload runbook](../../../runbooks/local/adding-a-workload.md) and the `add-workload` skill.

## policies

### Traps

- **Admission never sees kube-system, kube-public, kube-node-lease, flux-system, or policies**: every CEL policy's fine-grained webhook (`vpol.validate.kyverno.svc-fail-finegrained-<name>`, `gpol.…`) inherits `config.webhooks.namespaceSelector`. There, ValidatingPolicies are report-only (background scans still write PolicyReports) and GeneratingPolicies generate nothing, silently: no error, no event. kube-system workloads need explicit manifests.
- **Exceptions match name prefixes (`startsWith`), never exact names (`==`)**: background scans evaluate autogen pod-level rules against hash-suffixed pod names, so an exact-name exception matches the Deployment but never its pods, and every rollout re-creates a failing report.
- **PolicyReports for unmatched resources are never retracted**: a fixed or deleted subject keeps its stale failing report. `policy_report` lists them; `policy_report --clean` deletes them.
- **Helm hook jobs are admission-checked too**: render and size them when adopting a chart (known-proofed list in the `add-workload` skill). The `kyverno-scale-to-zero` uninstall hook can wedge a HelmRelease deletion (finalizer steps in the `helmrelease-stuck` skill).
- **`deny-shell-entrypoint` and the tetragon exec deny-lists move in lockstep**: the binary lists are verbatim copies. A binary in one layer only is a silent gap (runtime kills, admission passes) or a wedge (admission denies pods the runtime layer accepts). Admission matches the command as written and tetragon the resolved file, which is why the shared list carries `/bin/busybox` (the resolved target of every alpine applet; [security README](../security/README.md) `## tetragon exec-deny-list`). The backstop exists because container-init execs escape tetragon's pod-scoped enforcement.
- **Kubelet PSS admission is invisible to kyverno and `policy_report`**: a pod denied by namespace PSS labels fails at creation (`Error creating: … violates PodSecurity` in FailedCreate events), never as a policy failure. PSS labels ride the Namespace object, so two appliers of one Namespace can SSA-clobber each other's label set (mechanism: the namespace-migration runbook).

### Facts

- **13 ValidatingPolicies, all Deny mode**, plus one GeneratingPolicy; objects and per-policy notes in [policies-config](../policies-config/README.md).
- **Admission requirements** (non-compliant pods and jobs are rejected): every container and initContainer has cpu/memory requests and limits; pinned image tags (no `:latest`); `runAsNonRoot`; seccompProfile `RuntimeDefault`; capabilities drop `ALL`; no host namespaces, hostPath, host ports, privileged, privilege escalation, or proc mount; `terminationGracePeriodSeconds >= 5` (unset = 30s passes; the 1s system agents are excepted); no shell or interpreter as an explicit command in the operator namespaces.
- **preStop hooks are a convention, not policy**: kyverno can't validate hook effectiveness (`add-workload` skill, §2).
- **Autogen covers controllers but not ReplicaSets** (no old-RS noise).

## kyverno

### Traps

- **Controllers run on the pod network**: the `# hostNetwork: true # remove in the cloud` lines in `clusters/local/policies/kyverno-values.yaml` are commented out, and live pods carry 10.244.x IPs. Webhook reachability comes from the `policies` CNP (`kube-apiserver`/`host`/`remote-node` → 9443, 443), not host networking.
- **Values nesting is silent**: `admissionController.container.resources` is nested (unlike background/cleanup/reports); `config.webhooks` is a map (a list is dropped by the helm merge); JSON logging is `features.logging.format: json` (top-level `logging:`, `config.logging:`, and `global.logging:` render `text`).
- **The default registry fails through the pull-through cache**: reg.kyverno.io is a vanity proxy of ghcr (token realm `ghcr.io/token`) and angos serves a 404 (`angos_pull_through_total` miss), so `global.image.registry: ghcr.io` (same content).

### Facts

- **Release**: `kyverno.helm-release.yaml` (`timeout: 10m`), namespace `policies` per the namespace convention. PolicyExceptions are read from there (`features.policyExceptions.namespace: policies`); `config.resourceFiltersInclude: ["[*/*,policies,*]"]` keeps kyverno's own namespace in its engine's scope.
- **Webhook exclusion** (`config.webhooks.namespaceSelector`): NotIn kube-system, kube-public, kube-node-lease, flux-system, policies — deliberate, not drift: kyverno is flux-deployed, so Deny (fail-closed `failurePolicy`) on flux pods is a mutual heal loop (a denied or unreachable webhook leaves flux unable to heal kyverno), and `policies` is chart-enforced excluded regardless (self-deadlock: the chart adds its own `NotIn [policies]` to every fine-grained webhook). In those namespaces ValidatingPolicies only report (background scans write PolicyReports within 1h); the runtime backstop is tetragon's exec deny-lists (`exec-deny-list-flux-system`, `exec-deny-list-policies`).
- **Namespace PSS `privileged`** comes from the local overlay patch `clusters/local/namespaces/policies-pss-labels.patch.yaml`; the base namespace is label-free ([namespaces README](../namespaces/README.md)).
- **Background scan interval 1h** (live, the chart default): 5m ramped the reports-controller to 5+ cores.

### Sizing

- **admission-controller** 15m/208Mi · 500m/300Mi: steady 120Mi, peak × 1.2.
- **reports-controller** 20m/160Mi · 2000m/240Mi: 7d peak 101m CPU during scan churn (the limit keeps burst room); memory sawtooth peaks ~178Mi in the hourly background scan, and 160Mi covers the scan-driven baseline.
- **background-controller** 10m/105Mi · 500m/158Mi, **cleanup-controller** 10m/61Mi · 500m/92Mi (VPA-shaped, limit 1.5×). Namespace quota: [policies-config](../policies-config/README.md) `## quotas`.
