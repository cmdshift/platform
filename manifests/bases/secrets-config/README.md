# secrets-config

Config for the [secrets](../secrets/README.md) group: the live ClusterSecretStore (`clusters/local/secrets-config/`), the namespace ResourceQuota, and the ESO VPAs.

## secrets-config

### Facts

- **VPAs**: `external-secrets`, `external-secrets-cert-controller`, `external-secrets-webhook`, Off mode ([autoscaling](../autoscaling/README.md)).

## main

### Traps

- **The store's `conditions` gate which namespaces it serves**: a workload in a new namespace needs that namespace added to the list, or its ExternalSecrets never sync.
- **Secrets-server paths mirror namespaces** (`/www/<namespace>/<key>`): when a namespace is born or renamed, the terraform upload path (`cluster/local/secrets/`) and the ExternalSecret's `key` move together (e.g. `certificates/intermediate-ca`).
- **Plain `:80` is required**: the webhook provider forces HTTPS otherwise.
- **`remoteRef.key` arrives URL-encoded**: the store URL template un-escapes it (`replace "%2F" "/"`), so a `<namespace>/<key>` path reaches the server intact.

### Facts

- **ClusterSecretStore `main`**: the ESO webhook provider against `http://secrets.cloud.test:80/<key>`, `result.jsonPath: "$"`.
- **House shape for ExternalSecrets**: `clusters/local/backups-config/velero-s3-credentials.external-secret.yaml` ([backups-config](../backups-config/README.md)).

## quotas

### Sizing

- **`secrets.resource-quota.yaml`**: requests 100m/500Mi, limits 1500m/750Mi, 8 pods; 2× request-sum headroom. Audit: VPA-shaped request sum 183Mi, P99s ≤64Mi, surge fit clean.
