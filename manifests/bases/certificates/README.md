# certificates

cert-manager and kubelet-csr-approver. The issuers, quota, and VPAs live in [certificates-config](../certificates-config/README.md).

## certificates

### Facts

- **Consumers**: `datastores` dependsOn `certificates` for the opensearch-operator webhook (cert-manager-issued; its chart's render-time `lookup` fails without the API). `networking` dependsOn `certificates` + `certificates-config` for the gateway certificates. metrics-server needs the kubelet-serving CSRs that kubelet-csr-approver approves ([autoscaling](../autoscaling/README.md)).

## cert-manager

### Traps

- **Values keys are all-lowercase** (`startupapicheck`): camelCase fails the chart schema and blocks the whole dependency chain.
- **Vendored cert-manager wiring bakes the namespace at render time**: `cert-manager.io/inject-ca-from` annotations and Certificate `dnsNames` in vendored renders name the namespace literally; moving or renaming the namespace needs a re-render.
- **The trigger controller ignores key-shape spec changes**: editing `spec.privateKey.encoding` (or any key-shape field) leaves the Certificate `Ready` on its old revision while the spec disagrees with the secret. Delete the secret; cert-manager re-issues at the new shape immediately.
- **Two Certificates pointing at one `secretName` conflict**: the newer one stalls with `conflicting Certificates pointing to the same secret`; delete the shared secret so each issues into its own.

### Facts

- **Explicit container-level uid/gid** (hardening baseline): the image runs as 65532, and the chart leaves the gid implicit 0.

### Sizing

- Evidence is 7d max, cross-checked against VPA; requests = peak × 1.2, limits 1.5×.
- **Controller**: 7d max 34Mi / VPA 47Mi → 40Mi/60Mi.
- **Webhook**: 7d max 30Mi / VPA 35Mi → 40Mi/60Mi.
- **cainjector**: 10m/89Mi requests, 200m/134Mi limits (VPA 89Mi).

## kubelet-csr-approver

### Facts

- Runs in `kube-system` (cluster plumbing, per the namespace convention). It approves the kubelet-serving CSRs that metrics-server's kubelet TLS scrapes need.
