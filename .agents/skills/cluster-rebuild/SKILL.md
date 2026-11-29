---
name: cluster-rebuild
description: Fresh terraform bootstrap of the Talos-in-Docker cluster — the just commands, the ~10m one-shot convergence timeline, the post-rebuild verification table, and what data is wiped. Use when rebuilding the cluster or validating a fresh bootstrap.
---

# Cluster rebuild (fresh bootstrap)

Validated end-to-end: the whole platform converges in **one shot, no manual intervention** — bootstrap helm hooks create the pipeline's own Bucket + root Kustomization, and the flux tree takes it from there.

## Prerequisites

- Root CA must pre-exist at `cluster/local/.temp/tls/` (`root_ca.crt`/`root_ca.key`) — provision on the host with the `step` commands in the root README (`STEPPATH` is pre-set by direnv); the intermediate CA + `*.cloud.test` wildcard leaf are terraform-managed by `cluster/local/certs/` (cmdshift/platform#192) — skip if already present
- Nothing running that you care about — see data implications below

## Procedure

```
just cluster apply      # docker network, companions, talos nodes, kubeconfig (.temp/kubeconfig)
just bootstrap apply    # cilium + flux helm releases + the Bucket/root hooks
```

**Destroy + recreate from scratch (operator recipe):**
1. `just bootstrap destroy` **always fails** — `lifecycle.prevent_destroy` guards the flux state (bucket_credentials, helm_release.flux, …), and the plan error ("Instance cannot be destroyed") IS that guard, not a problem to fix (on a cluster that's already down it fails earlier, at the readiness poll — same verdict). Skip it (or run it and ignore the failure); the cluster module is destroyed *underneath* the bootstrap state and `bootstrap apply` reinstalls flux onto the fresh cluster.
2. `just cluster destroy -auto-approve` (~1m, wipes PVCs; rustfs data persists on its docker volume — see data implications).
3. `just cluster apply -auto-approve` (~1m cold; the load LB's resource holds ~45s until every HTTP companion answers non-5xx, and the image pushes wait on it — `cluster/local/load/README.md`, incl. the taint-on-timeout `untaint` recovery. Not node-health-gated — returns after the machine-config applies + bootstrap, and the bootstrap API gate in step 4 owns readiness; the former `talos_cluster_health` node-health gate was removed as redundant, cmdshift/platform#73). **If it hangs at `talos_machine_bootstrap`**: root cause is a stale host port binding after container churn — the published path accepts but black-holes (first root-caused on Docker Desktop's VM publisher; shape documented in the runbook). Recovery: kill the apply, `docker restart $(docker ps -q --filter name=cloud-test)` (an LB restart — the ctrl nodes keep running), re-run the apply — only bootstrap + kubeconfig remain and they land in seconds. The provider now fails fast (10s timeouts) instead of its old silent 10m retry. Verify with `curl -skf --max-time 3 https://127.0.0.1:6443/version` — 401 = binding alive; TLS `SSL_ERROR_SYSCALL` right after a restart = publisher alive, API still booting (~60s), NOT a stale binding (a stale binding is a silent hang with no TLS stage) — don't restart twice. Non-interactive shells MUST pass `-auto-approve` (the approval prompt EOFs otherwise).
4. `just bootstrap apply -auto-approve` (~90s incl. the API-up gate; 4 resources). The bootstrap module **gates itself on an apiserver readiness poll** (cmdshift/platform#72): the apply blocks in plan polling the kube API until it answers, then applies — no wait, no re-run (**nodes Ready ≠ API serving** is the poll's problem now, not the operator's; bootstrap apply stays idempotent regardless). A gate timeout ≈ genuinely broken — suspect the stale Docker port binding (step 3's recovery), not timing.
5. Everything reconciles eventually — the dependency chain below takes ~10m; the trivy cold-start race pod (below) is expected. First-converge blips that self-heal (ClusterIssuer Failed→Ready, one cnpg-crds `Source is not ready` poll, kyverno image-pull retries) are catalogued in the runbook's verification section.
6. **If a node-level fix is ever needed post-apply** (e.g. an apiserver static-pod render failure wedged the ctrl node): container mode does NOT support `talosctl reboot` (`FailedPrecondition: method is not supported in container mode`) — `docker restart <ctrl-container>` is the convergence path (~30s to Ready; k8s API drops briefly). Post-mortem: [runbooks/local/incidents.md](../../../runbooks/local/incidents.md) (cmdshift/platform#90). Note: **a machine-config template change needs a full rebuild** — the cmdshift/platform#73 apply-to-running-nodes path was removed in cmdshift/platform#140 (configless boot behind the leastconn LB fails nondeterministically; post-mortem in the incidents runbook).
7. **If etcd wedges mid-boot** ("Preparing"/"waiting to join" after a machine-config apply restarted the apiserver while etcd was still forming — cmdshift/platform#131): don't attempt surgical recovery — full destroy/apply is the procedure (the snapshot-restore path now exists and is drilled, but it recovers *state*, not a half-formed boot; for a boot wedge the rebuild stays the move). Related trap: `--oidc-ca-file` without `cluster.apiServer.extraVolumes` crash-loops the apiserver with NO container logs — fingerprint + the rendered-machine-config diagnosis in the runbook.

Expect **~10 minutes**, progressing through the dependency chain in order:

```
sources → crds → namespaces → security (tetragon) → autoscaling (vpa) → security-config
→ secrets → certificates → certificates-config
→ networking (cilium: the long pole; encryption = wireguard, cmdshift/platform#41)
→ flux → flux-config (adopts the Bucket + root) → policies
→ storage → datastores → access → observability → observability-config
→ backups → scanning
```

Every pod-running group waits on `security-config` (`dependency_audit` enforces it) — a stall in the first line holds the whole tree.

Watch with `flux_wait` (interactive cap ~15), or `flux_wait -c` for an instant no-reconcile verdict.

## Post-rebuild verification

| Check | Command | Expect |
|---|---|---|
| Kustomizations | `flux_wait -c` | exit 0, all Ready |
| HelmReleases | `kubectl get helmreleases -A` | all True; per-release: `helm_wait -c <ns> <name>` |
| Tetragon policies | `tetra --server-address localhost:54321 tracingpolicy list` (after `kubectl -n security port-forward ds/tetragon 54321:54321`) | deny-list policies enabled + enforce; FILTERID non-zero for privileges-raise + sensitive-host-paths |
| **Tetragon enforcement live** | `tetragon_probe exec-deny-list-flux-system` | **exit 137 + NENFORCE +1** — **MANDATORY**: proves the policy loaded and kills (fresh pod). Bootstrap-window invisibility is prevented by the `security-config` gate; if it reads 0, roll-restart the deny-list workloads (flux controllers one at a time) and re-probe. Existing-pod visibility: security/README.md |
| Policy load failures | `prometheus_query 'tetragon_tracingpolicy_loaded{state=~"error\|load_error"} > 0'` | empty (the gauge exports zero-valued states too — filter with `> 0`); O2-backed since the store decision (cmdshift/platform#186) — if O2 is down, verify via `tetra tracingpolicy list` states instead |
| flux-config adoption | `kubectl -n flux-system get kustomization local -o json --show-managed-fields` | `kustomize-controller` owns the spec |
| Velero BSL | `kubectl -n backups get bsl default` | `Available` |
| Rustfs buckets | `rustfs ls main/` | `flux`, `backups`, `openobserve` |
| OpenObserve | `kubectl -n observability get pods -l app.kubernetes.io/name=openobserve` | 1/1 Running, ingesting; dashboards + 18 alerts synced by the `openobserve-sync` Job (`kubectl -n observability logs job/openobserve-sync` ends "sync complete", cmdshift/platform#206) |
| Alert delivery | `mailpit -s watchdog`, then `mailpit -b <id>` | watchdog heartbeat email present with body (always-firing detector; O2 → SMTP → mailpit, cmdshift/platform#206) |
| Host API path | `curl -skf --max-time 3 https://127.0.0.1:6443/version` | 401 = LB publisher alive (the binding is on the `load` container) |
| Rauthy discovery | `curl -s https://auth.cloud.test/auth/v1/.well-known/openid-configuration` | 200; `issuer` == `https://auth.cloud.test/auth/v1/` exactly (trailing slash — apiserver exact-match, cmdshift/platform#154) |
| Kubelet-serving CSRs | `kubectl get csr` | Pending until manually approved (`kubectl get csr -o name \| xargs -I{} kubectl certificate approve {}`) — nodes don't go Ready until then |
| OIDC kubeconfig | `kubectl --kubeconfig .temp/kubeconfig-oidc get nodes` | Lists nodes (user `admin@cloud.test` → rauthy group `platform-admin` → `cluster-admin` via the `access/` group bindings, cmdshift/platform#91); impersonation check: `kubectl auth can-i list secrets -n default --as=u --as-group=platform-view` → no |
| OIDC viewer | login as `viewer`/`viewer123` → `get secrets -n default` | Forbidden (platform-view → built-in `view`: pods yes, secrets/nodes no). kubelogin cache is per-issuer+client, NOT per-user — delete `~/.kube/cache/oidc-login/` between identities; the `auth.cloud.test` SSO cookie decides who the browser flow logs in as |
| Ingress | `curl -s -o /dev/null -w '%{http_code}' http://local.test` | 404 = correct wiring with zero HTTPRoutes (`server: envoy` header proves the Gateway path); 503 = haproxy backends down |
| Admin ingress | `curl -sk -o /dev/null -w '%{http_code}' https://openobserve.local.test` | 302 to `auth.cloud.test` login (PKCE S256 in the URL); full flow: login `admin`/`admin123` → 200 O2 UI behind `openobserve-auth-proxy` (`hubble.local.test` behaves the same; cmdshift/platform#41, access/README) |
| Trivy scan pod | `kubectl -n scanning get pods` | one `scan-vulnerabilityreport-*` pod in `Error` is EXPECTED (see below); all later scans `Completed`, VulnerabilityReports accumulating |
| PolicyReports | `policy_report` | 0 failures |

**Trivy cold-start race (expected, mostly self-healing):** the operator's Deployment goes ready ~16s before its first scan job, but the `trivy-server-0` StatefulSet (cache server, same release) starts ~75s later — the first job (the cluster-SBOM scan) dies with `dial tcp trivy-service:4954: connect: connection refused`. The operator deletes the failed job (30s retry delay) and all *workload* scans re-run fine; `dependsOn: networking` would NOT fix this — the race is between two resources of one helm release, and networking is Ready long before. The one artifact that does NOT self-heal: the `ClusterSbomReport` stays status-less (the operator treats its server-side cached SBOM as valid and won't re-scan until the report TTL/server cache expires). Nothing consumes that report locally — leave it, or delete it + restart the operator (note: a restart alone does NOT regenerate it).

## Data implications

A full destroy/apply wipes everything not in the local manifests **except** two docker volumes that outlive the terraform state: `platform-registry-data` (image cache) and `platform-storage-data` (all rustfs buckets — S3 data, velero backups included, survives):

- local-path PVCs and everything on them (openobserve's SQLite/WAL metadata — dashboards/alerts re-sync via the `openobserve-sync` Job, cmdshift/platform#206)
- the rustfs container itself — it re-provisions idempotently against the persistent volume; `flux` re-populates via sync

If the rebuild stalls: load the `reconcile-stuck` skill (kustomization failures) or `pipeline-wedged` (manifests stop applying).

## Full detail

[runbooks/local/cluster-rebuild.md](../../../runbooks/local/cluster-rebuild.md)
