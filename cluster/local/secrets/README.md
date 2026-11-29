# secrets

The secrets-server companion: the External Secrets webhook provider's backend.

## secrets

### Traps

- **The oauth2-proxy `client-secret` must match rauthy's `clients.json` byte-for-byte** (the `oauth2-proxy` client; rauthy requires ≥64 chars, `[a-zA-Z0-9]` only). Change them together ([auth/README.md](../auth/README.md)).
- **Certs must exist before this module applies.** Cert/key files are read from `${path.module}/../.temp/tls/`: the intermediate CA comes from the `certs` module, and the root CA is host-provisioned.
- **Keep payloads flat.** The webhook provider serves whole JSON docs with no property projection, so one payload is one server path and ExternalSecret `dataFrom` extracts map its keys directly.
- **The age private key lives only in tfstate.** `age_secret_key.etcd_backup` stays in state; the served payload is the public recipient. Decryption procedure: [runbooks/local/etcd-backups.md](../../../runbooks/local/etcd-backups.md).

### Facts

- **Server**: busybox `httpd` (`10.0.128.2:80`, `secrets.cloud.test` behind the LB, 64Mi) serving flat JSON files over plain HTTP at `/www/<namespace>/<name>`. The paths mirror the cluster namespaces of their consumers.
- **All credentials are lab-tier plaintext locals**, the same trust level as the rest of the testbed. The payload files are world-readable by design (no auth on the httpd).
- **Payloads** (`locals.tf`, uploaded in `main.tf`):
  - `certificates/intermediate-ca`: the cert-manager CA issuer (TLS chain trust).
  - `flux-system/bucket-credentials`: the flux Bucket source (S3 creds for the manifests bucket).
  - `observability/openobserve-credentials`: the O2 root user (UI/API/alert webhook auth).
  - `observability/openobserve-s3-credentials`: O2's rustfs bucket user.
  - `backups/velero-s3-credentials`: the velero BSL (ini-style profile payload).
  - `backups/talos-backup-s3-credentials`: talos-backup (env-style `AWS_*` keys for the Go SDK env chain).
  - `backups/talos-backup-age-public-key`: the `age` recipient for etcd backup encryption.
  - `access/oauth2-proxy-credentials`: every oauth2-proxy instance (shared client + cookie secret; the cookie must match for the `.local.test` SSO cookie to validate across apps).
  - `access/platform-root-ca`: the TLS trust anchor for `auth.cloud.test`.
