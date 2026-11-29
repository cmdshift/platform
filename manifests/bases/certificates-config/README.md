# certificates-config

Config for the [certificates](../certificates/README.md) group: the ClusterIssuers, the namespace ResourceQuota, and the cert-manager VPAs.

## certificates-config

### Facts

- **Health gate**: the group's Kustomization CR carries a ClusterIssuer Ready `healthCheckExprs` entry, so dependents (`networking`) wait for usable issuers.
- **dependsOn** `certificates` + `secrets-config` (the intermediate CA arrives through an ExternalSecret).
- **VPAs**: `cert-manager`, `cert-manager-cainjector`, `cert-manager-webhook`, Off mode ([autoscaling](../autoscaling/README.md)).

## intermediate-ca

### Facts

- **Overlay** (`clusters/local/certificates-config/`): ClusterIssuer `intermediate-ca` (CA issuer on secret `intermediate-ca`) + ExternalSecret `intermediate-ca` (secrets-server key `certificates/intermediate-ca`, `type: kubernetes.io/tls`, `creationPolicy: Orphan`).
- **Consumer**: the `local-test` Gateway's `cert-manager.io/cluster-issuer: intermediate-ca` ([networking-config](../networking-config/README.md)).

## selfsigned

### Facts

- ClusterIssuer `selfsigned` (base). No in-tree Certificate uses it.

## quotas

### Sizing

- **`certificates.resource-quota.yaml`**: requests 100m/500Mi, limits 1500m/750Mi, 8 pods; 2× request-sum headroom. Audit: VPA-shaped request sum 171Mi, P99s ≤73Mi, surge fit clean.
