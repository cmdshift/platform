# secrets

The External Secrets Operator. The ClusterSecretStore, quota, and VPAs live in [secrets-config](../secrets-config/README.md). Credentials come from the out-of-cluster secrets server (`secrets.cloud.test`, terraform-managed in `cluster/local/secrets/`).

## secrets

### Facts

- **Cloud**: the secrets server is a local companion; the cloud store and its URL are in [clusters/cloud/notes.md](../../clusters/cloud/notes.md).

## external-secrets-operator

### Facts

- **Explicit non-root gid at container level**: the chart sets `runAsUser: 1000` but leaves the gid implicit 0.

### Sizing

- Evidence is 7d max, cross-checked against VPA; requests = peak × 1.2, limits 1.5× (`clusters/local/secrets/external-secrets-values.yaml`).
- **Operator**: 7d max 41Mi / VPA 47Mi.
- **certController**: 75Mi request / 113Mi limit (VPA).
- **Webhook**: 31Mi / 47Mi.
