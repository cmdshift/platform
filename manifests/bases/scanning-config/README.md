# scanning-config

Config for the [scanning](../scanning/README.md) group: the vendored ClusterComplianceReports, the namespace ResourceQuota, and the VPAs.

## scanning-config

### Facts

- **VPAs**: `trivy-operator` and `trivy-server`, Off mode ([autoscaling](../autoscaling/README.md)).

## cluster-compliance-reports

### Traps

- **Re-vendor deliberately on chart bumps**: `k8s-{nsa-1.0,pss-baseline-0.1,pss-restricted-0.1}.cluster-compliance-report.yaml` are vendored from the aqua/trivy-operator chart. On a bump, diff the upstream spec templates; a delta in chart labels only needs no re-vendor, since the vendored files carry no chart labels.

### Facts

- **CIS is excluded**: the node-collector's hostPath mounts don't exist on Talos ([scanning README](../scanning/README.md) `## trivy-operator`).
- The chart renders no specs itself (`compliance.specs: []` in the trivy values).

## quotas

### Sizing

- **`scanning.resource-quota.yaml`**: requests 2/4Gi, limits 4/6Gi, 12 pods. It covers trivy-operator + trivy-server + up to 3 concurrent scan Jobs (`scanJobsConcurrentLimit`, ~768Mi peak each) + one rollout overlap.
- **Steady**: requests 512Mi (operator 448Mi + server 64Mi), limits 768Mi.
- **Worst case** (operator surge + 3 scan Jobs) fits all four faces; `limits.cpu` lands at exactly 4000m (operator 1000 + server 500 + surge 1000 + 3 × 500).
