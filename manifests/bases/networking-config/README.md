# networking-config

The cluster's CiliumNetworkPolicy and CiliumClusterwideNetworkPolicy set, plus the local `local-test` Gateway and its redirect HTTPRoute. Cilium chart traps live in the [networking README](../networking/README.md).

## networking-config

### Traps

- **Policy ports are post-DNAT targetPorts**: cilium enforces after service translation, so a rule for a Service on port 80 with targetPort 8081 must name 8081.
- **Selectors mirror the running pods' labels**, not labels a chart's docs imply.
- **A client that tries HTTPS first** against an `:80`-only rule burns dropped SYNs before its HTTP fallback (trivy: ~22 per pull). Hubble drops show the missing port.

### Facts

- **Model**: the `default-deny` CCNP denies egress cluster-wide, kube-system exempt; each namespace gets a CNP here carved out for its needs. New workloads copy the closest house pattern (`kube-apiserver` egress, intra-ns, `toFQDNs` for `*.cloud.test` companions); checklist in the `add-workload` skill.
- **Egress-only**: ingress is not default-denied, so metrics ports stay scrapeable with no ingress rules. `access`, `flux-system`, and `policies` carry ingress sections, which make ingress default-deny for their pods.
- **`${VAR}` tokens**: the companion FQDNs (`${S3_FQDN}`, `${SECRETS_FQDN}`, `${AUTH_FQDN}`, `${SMTP_FQDN}`, `${REGISTRY_FQDN}`) come from the group's Kustomization CR (`clusters/local/networking-config.yaml`, `postBuild.substitute`); mechanism: `## ${VAR} tokens` in [manifests/README.md](../../README.md). The CNP files are cluster-portable; a cloud cluster supplies its own values in its own CR. `check.trivy.dev` is not a token: it is the public upstream, the same on every cluster.
- **Companion ports**: cluster consumers reach the companions on plain `:80` through the companion haproxy; the auth companion is the exception (`:443`).

## default-deny

### Facts

- **`default-deny`** (CCNP): every pod outside kube-system gets egress default-deny, with one allow: UDP 53 to kube-dns with an L7 `dns` rule.
- **`allow-dns`** (CCNP): UDP 53 to kube-dns with `rules.dns` for every endpoint. The DNS rule routes lookups through cilium's DNS proxy, which `toFQDNs` rules need to learn the resolved IPs.

## allow-ingress-proxy-egress

### Traps

- **Gateway upstream dials need an egress rule**: under policy enforcement the `reserved:ingress` endpoint (the per-node Envoy L7LB) checks its own egress policy on the matched-route→upstream step. Without this CCNP the dial is denied as 403 `Access denied` (src `reserved:ingress` → dst `reserved:host`, the ClusterIP frontend identity) while every L3/L4 packet forwards (cilium/cilium#47617, cilium/cilium#43519).

### Facts

- Selects `reserved:ingress` and allows egress to the `cluster` and `host` entities: cilium's documented pattern for Gateway/ingress under network policy (servicemesh/ingress-and-network-policy).

## access

### Traps

- **Ingress `fromEntities: [ingress, host]` with no `toPorts`**: gateway→backend traffic arrives with the `reserved:ingress` identity, and without an explicit ingress allow cilium's L7 proxy denies it before it reaches the proxy pods (403 `Access denied` from envoy, while direct pod:4180 curls 302 fine). The gateway L7LB also checks its listener policy against the host/frontend identity, so restricting to 4180 denies that check itself (403 before any upstream dial).

### Facts

- **Egress hubble-ui :8081**: the selector matches the hubble-ui pods' real labels; Service port 80 maps to targetPort 8081, which the rule names.
- **Egress openobserve-standalone :5080**: openobserve-auth-proxy → the O2 UI/API upstream.
- **Egress `${AUTH_FQDN}` :443**: rauthy discovery and token endpoints, over TLS through the companion haproxy's :443 frontend (not the container's direct :8080).
- **Egress `${SECRETS_FQDN}` :80**: the secrets server (external-secrets uses plain :80).
- `access-auth-proxy` ReferenceGrant (kube-system) lets the `access` HTTPRoutes target the `hubble-ui` Service.

## scanning

### Traps

- **The intra-ns :4954 rule is load-bearing**: trivy-operator's health check and the scan Jobs' DB pulls hit the built-in trivy-server on :4954 (the chart's "4975" comment is stale; the template says 4954). Without the rule the probe is dropped, the negative result is cached for 10h, and vulnerability scanning silently never runs (the [scanning README](../scanning/README.md)).
- **The registry rule needs `:80` and `:443`**: trivy tries HTTPS first even against insecure-flagged registries. `:80` is the cluster-side pull path and `:443` the LB-terminated TLS; with `:80` alone every pull burns ~22 dropped SYNs before the HTTP fallback.

### Facts

- **Egress**: kube-apiserver (CRDs, leases); `${REGISTRY_FQDN}` :80 + :443 (all image and DB pulls go through the angos caching registry; scan-job images via the chart's `registry.mirror` rewrite, the DB via `dbRegistry`); `check.trivy.dev` :443 (trivy's version-check ping); intra-ns :4954.
- **Scan Jobs run in `scanning`** (chart default `scanJobsInSameNamespace: false`), so this one CNP covers them. No ingress section.

## namespace CNPs

### Facts

- **`flux-system`**: ingress from flux-system; egress kube-apiserver, intra-ns, observability :9093, and `world` :443 (Helm, OCI, and Git repos).
- **`kube-system`** (CCNP-exempt; belt and braces): kube-apiserver, host, `world` :53, `remote-node` :4244/:10250 (hubble, kubelet), hubble-relay :4245.
- **`policies`**: egress kube-apiserver, host, remote-node; ingress from kube-apiserver, host, and remote-node (node and KubePrism paths) to the kyverno webhook :9443/:443, intra-ns, and observability → metrics-port :8000 (the collector scrapes kyverno).
- **`security`**: kube-apiserver (`tetragon.enableK8sAPI`); host (the agent is hostNetwork, so node-local paths resolve via the host entity); kube-dns :53 with DNS rules, explicit because the agent uses `dnsPolicy: Default` (node resolv.conf), which the CCNP's kube-dns allow doesn't cover. No ingress section: tetra gRPC is loopback-only and never traverses cilium.
- **`backups`**: `${S3_FQDN}` :80 (rustfs), host (node-agent reads PVCs on the node), Talos apid :50000 (talos-backup pulls the etcd snapshot from the ctrl nodes).
- **`observability`**: kubelet :10250, kube-controller-manager :10257, kube-scheduler :10259 (the collector agent's scrapes); `${S3_FQDN}` :80 (O2 parquet data); `${SMTP_FQDN}` :25 (O2 alert mail, plain SMTP).
- **`secrets`**: kube-apiserver, `${SECRETS_FQDN}` :80.
- **`certificates`, `datastores`**: kube-apiserver + intra-ns. **`storage`**: kube-apiserver.

## local-test

### Facts

- **`local-test` Gateway** (`clusters/local/networking-config/`, namespace `default`): HTTP listeners on 30080 and HTTPS listeners on 30443 for `local.test` / `*.local.test`; `cert-manager.io/cluster-issuer: intermediate-ca` issues the shared `local-gateway-tls` cert.
- **`local-test-redirect` HTTPRoute**: HTTP→HTTPS redirect attached to the two HTTP listeners only; on the HTTPS listeners it would 301 in a loop. No port: cilium renders the scheme-implied 443, the host-facing port.
