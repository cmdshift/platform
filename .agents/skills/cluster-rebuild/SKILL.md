---
name: cluster-rebuild
description: Fresh terraform bootstrap of the Talos-in-Docker cluster — just commands, destroy/recreate recipe, ~10m one-shot convergence, post-rebuild verification, wiped data. Use to rebuild or validate a bootstrap. Runs in a subagent; the root agent dispatches it, never loads it.
---

# Cluster rebuild (fresh bootstrap)

The platform converges in one shot: bootstrap helm hooks create the Bucket and root Kustomization; flux does the rest. Detail: [runbooks/local/cluster-rebuild.md](../../../runbooks/local/cluster-rebuild.md).

## Prerequisites

- **Root CA** at `cluster/local/.temp/tls/root_ca.{crt,key}`; if missing, a human creates it with the `step` commands in the root README. Intermediate CA and `*.cloud.test` leaf are terraform-managed (`cluster/local/certs/`).
- **Nothing running you care about** (see Data).

## Procedure

Non-interactive shells pass `-auto-approve` (the prompt EOFs otherwise).

1. **`just bootstrap destroy` always fails**: `prevent_destroy` guards the flux state ("Instance cannot be destroyed"; a down cluster fails earlier, at the readiness poll). Skip it.
2. `just cluster destroy -auto-approve` (~1m; wipes PVCs).
3. `just cluster apply -auto-approve` (~1m). The load LB holds ~45s until every HTTP companion answers non-5xx; never kill the apply there (an interrupted create taints the LB; `untaint` recovery: `cluster/local/load/README.md`). It is not node-health-gated; step 4 owns readiness.
   - **Hang at `talos_machine_bootstrap`** = stale host port binding after container churn (accepts, black-holes; the provider fails in 10s). Kill the apply, `docker restart $(docker ps -q --filter name=cloud-test)` (LB only), re-run.
   - **Binding check**: `curl -skf --max-time 3 https://127.0.0.1:6443/version`: 401 = alive; `SSL_ERROR_SYSCALL` right after a restart = API booting (~60s), not stale (stale = silent hang, no TLS stage). Don't restart twice.
4. `just bootstrap apply -auto-approve` (~90s). It blocks in plan until the apiserver answers (no wait, no re-run); a gate timeout means suspect the stale binding.
5. Watch ~10m with `flux_wait` (cap ~15) or `flux_wait -c` (instant). Self-healing blips: ClusterIssuer Failed→Ready, one cnpg-crds `Source is not ready`, kyverno image-pull retries, the trivy race.

```
sources → crds → namespaces → security → autoscaling → security-config → secrets
→ certificates → certificates-config → networking (cilium, long pole) → flux
→ flux-config (adopts Bucket + root) → policies → storage → datastores → access
→ observability → observability-config → backups → scanning
```

Pod-running groups wait on `security-config` (`dependency_audit`), so a first-line stall holds the tree. Stalls: `reconcile-stuck` (kustomizations) or `pipeline-wedged` (nothing applies).

## Node-level traps

- **No `talosctl reboot` in container mode**: `docker restart <ctrl-container>` (~30s to Ready).
- **Machine-config template change = full rebuild**: configless boot behind the leastconn LB fails nondeterministically ([Machine config](../../../runbooks/local/cluster-rebuild.md)).
- **etcd wedged mid-boot** ("Preparing"/"waiting to join"): full destroy/apply; snapshot restore recovers state, not a half-formed boot.
- **`--oidc-ca-file` without `cluster.apiServer.extraVolumes`** crash-loops the apiserver with no logs (diagnosis: runbook).

## Post-rebuild verification

- `flux_wait -c` exit 0; `kubectl get helmreleases -A` all True (`helm_wait -c <ns> <name>`); `policy_report` 0 failures.
- **Tetragon**: `tetra … tracingpolicy list` shows deny-lists enforcing, FILTERID non-zero on privileges-raise and sensitive-host-paths; `prometheus_query 'tetragon_tracingpolicy_loaded{state=~"error|load_error"} > 0'` → empty (O2 down: list states).
- **Mandatory probe**: `tetragon_probe exec-deny-list-flux-system` → exit 137, NENFORCE +1 (fresh pod only; existing-pod visibility: security README; on 0, roll-restart flux controllers one at a time).
- `kubectl -n flux-system get kustomization local -o json --show-managed-fields`: `kustomize-controller` owns spec.
- `kubectl -n backups get bsl default` → `Available`; `rustfs ls main/` → `flux`, `backups`, `openobserve`.
- `kubectl -n observability logs job/openobserve-sync` ends "sync complete"; `mailpit -s watchdog` then `-b <id>` shows the heartbeat.
- `https://auth.cloud.test/auth/v1/.well-known/openid-configuration`: `issuer` is exactly `https://auth.cloud.test/auth/v1/` (trailing slash).
- `kubectl get csr` stays Pending until approved (`kubectl get csr -o name | xargs -I{} kubectl certificate approve {}`); nodes go Ready after.
- **OIDC**: `kubectl --kubeconfig .temp/kubeconfig-oidc get nodes` lists nodes; `kubectl auth can-i list secrets -n default --as=u --as-group=platform-view` → no; `viewer`/`viewer123` gets Forbidden on secrets. Between identities clear `~/.kube/cache/oidc-login/` (keyed per issuer+client, not user) and the `auth.cloud.test` SSO session.
- **Ingress**: `http://local.test` → 301 to https (`server: envoy`), `https://local.test` → 404, 503 = haproxy backends down; `https://openobserve.local.test` → 302 to `auth.cloud.test` (PKCE S256), `admin`/`admin123` reaches O2 (hubble too).
- `kubectl -n scanning get pods`: one `scan-vulnerabilityreport-*` in `Error` is expected; later scans `Completed`.

**Trivy race**: the first scan job dies on `trivy-service:4954: connection refused` (`trivy-server-0` starts ~75s after the operator, same release, so `dependsOn` can't help); workload scans re-run fine. The `ClusterSbomReport` stays status-less (unused locally); regenerating it takes delete + operator restart.

## Data

A destroy wipes all but four volumes: `platform-registry-data` (image cache), `platform-storage-data` (rustfs + velero), `platform-scanner-cache` (trivy DB), `platform-scanner-engine` (trivy binary). Local-path PVCs are lost (openobserve metadata re-syncs); rustfs re-provisions; `flux` re-populates via sync.
