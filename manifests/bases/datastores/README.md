# datastores

Datastore operators: cloudnative-pg, valkey-operator, strimzi-kafka-operator, opensearch-operator. Operators only; no datastore CR is instantiated. The quota and VPAs live in [datastores-config](../datastores-config/README.md). Adoption decision tree and traps: the `adopt-chart` skill and [runbooks/local/adopting-a-chart.md](../../../runbooks/local/adopting-a-chart.md).

## datastores

### Traps

- **The first CR is a sizing event**: when the first operator-scheduled datastore lands (e.g. Kafka brokers + entity operator + PVCs), it must fit `ResourceQuota/compute`, `datastores-config` gains `healthCheckExprs` for it, and the operator sizing gets re-audited.
- **CR-managed pods** take resources and securityContext in the CR spec, not in helm values.
- **A CRD-heavy first reconcile runs a discovery stampede against the apiserver** (24 CRDs in one operator's case): stacked with hourly scans and the nightly backup it stalled the apiserver in ~3-min waves on the shared local VM — a sizing reason the repo takes single-purpose operators only.

### Facts

- **dependsOn**: `namespaces`, `sources`, `crds` (the CNPG CRDs), `certificates` (the opensearch-operator chart's render-time lookup needs the cert-manager API), `networking`, `security-config`. `crds` gates nothing beyond that: the charts don't render-lookup CRDs, and the fail-closed webhooks fire only on their own CRs.
- **CNP** `networking-config/datastores.cilium-network-policy.yaml`: egress kube-apiserver + intra-ns for every pod (`endpointSelector: {}`). Ingress isn't default-denied, so future cross-namespace Kafka/OpenSearch/Postgres/Valkey clients connect without a CNP change.
- **Images** all run through the caching registry.

## cloudnative-pg

### Traps

- **CRDs exceed the 1MB release-secret cap**: the chart renders 1.27MB with its CRDs (they live in `templates/`), so `crds.create: false` and the 11 CRDs install via the `cnpg-crds` child kustomization ([crds](../crds/README.md)), built from upstream `config/crd` at the tag in `manifests/sources/cloudnative-pg-crds.git-repository.yaml`. Bump that tag in lockstep with the chart's appVersion.
- **The image tag is pinned explicitly** (`image.tag`, the appVersion default) for the no-floating-tags admission rule; move it with the chart.

### Facts

- Webhook certs self-rotate in the operator (no cert-manager).

### Sizing

- Manager 7d peak 6.1m/65Mi: requests 15m/96Mi, limits 1000m/144Mi (memory 1.5×). Provisional until a cluster CR runs.

## valkey-operator

### Traps

- **Metrics values nest under `metrics.`**: a top-level key is silently ignored (a top-level `serviceMonitor:` produced no ServiceMonitor after a green install).

### Facts

- **Clean chart**: CRDs in `crds/`, admission-clean by default, house-convention resources. HelmRelease `install.crds: Create` + `upgrade.crds: CreateReplace`. `metrics.enabled: true`; the collector scrapes the metrics Service.

### Sizing

- Requests 10m/35Mi, limit 53Mi (VPA 35Mi; 7d max 30Mi × 1.2).

## strimzi-kafka-operator

### Traps

- **Quay tags get silently re-pushed; verify the mirror digest on every bump**: quay re-pushed `1.3.1` with a fixed rebuild (`55460ee2…`, alias `1.3.1-1`), while the release-notes SBOM documents the vulnerable original (`55f43849…`). Never trust the SBOM digest. Ritual: HEAD `registry.cloud.test/v2/quay/strimzi/operator/manifests/<tag>` (`docker-content-digest` header) and compare it with the running pod's `imageID`; both must match. 1.3.1 is the first fixed chart (CVE-2026-114406 ca-certificates, CVE-2026-114938 java-21-openjdk).
- **Outside the `exec-deny-list-datastores` scope by necessity**: the entrypoint execs `env→bash→script` (the script computes JVM heap from container memory before exec'ing java), with no values knob. Deny-list enforcement would kill every startup, and tetragon selectors can't exempt one binary in a way that survives image bumps. The operator stays admission-restricted, and exec-inventory still records its execs. Future Kafka CR pods don't carry the chart's instance label, so they are out of scope too.
- **Random restarts are usually by design**: the operator exits 1 on leader loss after a 401 Unauthorized on the Lease GET (kube-apiserver token validation) and self-heals via the Deployment. Correlate restarts with apiserver auth latency before treating them as a fault. An upgrade landing in a 401 burst can re-wedge the release; a quota-blocked surge pod is the other wedge (`## quotas` in datastores-config).

### Facts

- **OCI chart**: the `strimzi` HelmRepository is `oci://quay.io/strimzi-helm`; `version` must match the OCI tag exactly ([sources](../sources/README.md)). Upstream repo: `strimzi/strimzi-kafka-operator`.
- **CRDs** (10, `Kafka`/`KafkaTopic`/`KafkaUser`/…) ship in `crds/` (~838KB, never in the release secret): HelmRelease `install.crds: Create` + `upgrade.crds: CreateReplace`, since flux defaults to create-only and chart bumps would skip CRD upgrades.
- No hook Jobs, no webhooks, no cert-manager; Restricted-PSS security contexts by default. Images are `quay.io/strimzi/*`, already in the angos map.

### Sizing

- 7d P99 252Mi × 1.2 ≈ 302Mi / VPA 309Mi: requests 15m/320Mi, limit 1.5× = 480Mi. The memory limit drives JVM heap sizing. Re-check when the first Kafka CR lands.

## opensearch-operator

### Traps

- **CRDs fit the 1MB cap only with `legacyAPI.enabled: false`**: they render from `templates/` into the release secret, and the chart defaults add 10 deprecated `opensearch.opster.io` CRDs (1.21MB, install fails; legacy off = 660KB). Bump gate: `helm template | wc -c` stays under 1MB on every chart bump; `opensearch.org_opensearchclusters` alone is 588KB and growing.
- **No CNPG-style child kustomization**: upstream `opensearch-operator/config/crd` also ships a full `servicemonitors.monitoring.coreos.com` CRD copy (controller-gen v0.6.2), which would install a foreign CRD (no `monitoring.coreos.com` CRD exists here). Vendoring only the org files means a regen burden.
- **The webhook is cert-manager-issued**, unlike CNPG's self-rotation: a live `lookup` in the chart fails hard without the cert-manager API, hence `dependsOn: certificates`. The chart renders its own self-signed namespaced Issuer + Certificate. The webhook (`Fail`) fires only on `opensearch.org` CRs.

### Facts

- **CRDs**: `OpenSearchCluster` + 9 policy/user CRs (10 `opensearch.org` CRDs).
- **Security**: Restricted PSS needs the seccompProfile (pod + container) and caps-drop values. The image is distroless (`USER 65532`, entrypoint `/manager` direct), so it sits inside the exec-deny-list scope.
- **Metrics** bind localhost:8080 (apiserver-proxied); a scrape job waits for a cluster CR.

### Sizing

- Requests 15m/61Mi, limit 92Mi (VPA 61Mi). Provisional until a cluster CR runs.
