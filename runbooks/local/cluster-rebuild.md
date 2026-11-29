# Cluster rebuild (fresh bootstrap)

The `cluster-rebuild` skill holds the procedure: prerequisites, destroy/recreate, hang recovery, convergence order, verification, data implications. This runbook holds the diagnostics, companion landmines, and no-rebuild recovery paths behind it. Module traps: [cluster/local/README.md](../../cluster/local/README.md) and the module READMEs it lists.

## Apply mechanics

- **`cluster apply` is not health-gated**: it returns after the machine-config applies and the bootstrap, with no node-health read. The bootstrap root's apiserver readiness poll is the gate.
- **Killing a hung apply**: run it in the background and kill it only while it hangs at `talos_machine_bootstrap`. A cold apply holds ~45s at `module.load.docker_container.load: Still creating…` (the companion health gate, [load/README.md](../../cluster/local/load/README.md) `## health gate`); killing it there taints the LB.

```
just cluster apply -auto-approve > .agents/temp/cluster-apply.log 2>&1 & PID=$!
kill $PID; pkill -f "chdir=cluster/local apply"   # only on a talos_machine_bootstrap hang
```

## Bootstrap API gate

- **Mechanism**: `bootstrap apply` polls `${local.k8s_client_config.host}/version` with a CA-pinned `data "http"` check (`request_timeout_ms = 3000`, `retry` 60 × 1s) that gates `kubernetes_namespace_v1.flux_system` and `helm_release.cilium` (the flux release gates transitively). It blocks in plan until the API answers, then applies.
- **Any HTTP response over a CA-valid TLS handshake counts as ready**: unauthenticated probes return 401 (anonymous auth is disabled). The CA pin proves endpoint identity, so the gate survives auth-policy changes across Talos upgrades.
- **Budget**: 60 × 1s ≈ 60s of connection-refused window, ~2× the observed 20-30s. A healthy cluster plans instantly (`No changes`); a closed port fails in ~2s ("giving up after 4 attempt(s): connection refused"). A hung connection (the stale binding accepts, then black-holes) costs +3s per attempt, ~4m worst case to a bounded error. A gate timeout means suspect the stale binding.
- **On a down cluster** `terraform plan` polls ~60s before erroring, and `bootstrap destroy` fails at the data-source read before `prevent_destroy` fires.

## Stale port binding

The trap, the `curl` check, and the LB-restart recovery: [cluster/local/README.md](../../cluster/local/README.md) `## cluster/local`. Lessons beyond it:

- **Cause**: when a port-publishing container is destroyed and recreated within ~a minute, the host listener still accepts (SYN-ACK, ESTABLISHED) but no bytes reach the container. Docker Desktop's VM publisher (`com.docker.backend`) is the known source, and OrbStack is the recommended macOS host; the shape (a published path that accepts and never delivers) diagnoses any host→container publish wedge.
- **Trigger**: back-to-back churn (killed apply → destroy → apply); a fresh apply after a clean destroy rarely trips it. It is per-container, not per-port: companions hit it after a docker daemon restart too.
- **Untimed fingerprint**: without the 10s timeouts in `nodes/main.tf`, `talos_machine_bootstrap` retries for its 10m default and fails `rpc error: code = Unavailable desc = "transport: authentication handshake failed: context deadline exceeded"`.
- **Isolate wiring from publisher**: if the container's own frontend answers from inside (`docker exec <container> sh -c 'printf "GET / HTTP/1.0\r\n\r\n" | nc -w3 127.0.0.1 <port>'`), the wiring is proven and only the host→container path is dead.
- **Provider side**: `lsof -nP -p <provider-pid> | rg 50000` shows ESTABLISHED to `127.0.0.1:50000` while the node never logs the connection. Traffic inside the docker network (kubelet → API) keeps working.
- **Escalation ladder**: container restart → terraform recreate → `docker network disconnect/connect` → docker daemon restart. A wedge can outlive every container-level rung (`docker port` correct, host TCP accepts, bytes sent, no response) while other containers on the same publisher serve healthy forwards; only the daemon restart cleared it.

## Host → companion path

`*.cloud.test` resolves to `127.0.0.1`, the load container's port publisher. If host curls to mail, secrets, or s3 hang while the cluster works (internal traffic is unaffected; check `docker logs cloud-test`), `docker restart cloud-test` re-establishes the binding. Docker Desktop's VM publisher is the flakier path.

## Multi-ctrl ceiling

The default is `ctrl_nodes = 1` (single etcd). Three ctrl nodes ran clean on a Linux host (install burst re-verified, ctrl CPU ≤26%) but saturated a macOS VM (175-200% CPU, etcd `request timed out` stalls): a host CPU/IOPS limit, not a software defect. Re-verify the install burst on the target host before raising the count.
- **etcd health flaps are flaps, not restarts**: `talosctl services` on the ctrl shows `Health check failed: context deadline exceeded` waves where LAST CHANGE is the last flap, not a boot. Overlapping load waves (hourly trivy scans, the nightly velero backup, a CRD-heavy first reconcile) can stall the apiserver in ~3-min waves — no OOM kills, nodes healthy; check the ctrl's busiest-core CPU and let the controllers self-recover before diagnosing software.

## Machine config

- **A template change needs a full rebuild** ([nodes/README.md](../../cluster/local/nodes/README.md) `## nodes`). A maintenance-mode node's apid is unauthenticated and self-signed, so any leastconn LB in front of a mixed configured/maintenance pool breaks CA-verified provisioning nondeterministically: worker applies fail `certificate signed by unknown authority`, and bootstrap fails `bootstrap is only available on control plane nodes`. USERDATA plus `ignore_changes = [env]` is what makes the LB shape safe. Registry-map changes are companion-side only (an angos container recreate), so they never need a rebuild.
- **`--oidc-ca-file` without `cluster.apiServer.extraVolumes` crash-loops the apiserver with no container logs.** The CA is a machine.files cert planted ctrl-only (`nodes/templates/ctrl.tftpl.yaml`, `/var/etc/oidc/ca.crt`), but the static pod renders a fixed hostPath set, so without the extra volume (Talos field names `hostPath`/`mountPath`/`readonly`, not `containerPath`/`readOnly`) the container exits at OIDC init within seconds. **Fingerprint**: etcd healthy, the apiserver static pod "rendered", every StartContainer failing, and `--oidc-ca-file` the only new path in the args. `talosctl logs -k` never catches the container alive; no logs is itself the clue. **Diagnosis**: preview the rendered machine config (`terraform state pull` → `data.talos_machine_configuration.ctrl.machine_configuration` → `yaml.safe_load_all`, multi-doc) and check the apiserver's volumes and mounts. Same strict-decoder family as an unknown audit-policy field: validate any new field against the running Talos version's schema.
- **etcd stuck "Preparing"/"waiting to join" after a machine-config apply** (the apply restarted the apiserver while etcd was still forming) does not self-heal. Full destroy/apply is the procedure; surgical etcd recovery on a partially formed cluster is an open gap, so don't sink time into it.

## Companions: the caching registry

- **Map and resolution**: [registry/README.md](../../cluster/local/registry/README.md) `## registry` (upstream list in `registry/locals.tf`, the `?ns=` wildcard mirror). After a first fetch, node image pulls never leave the docker network, which is why rebuilds are fast.
- **The wildcard is strict** (`skipFallback: true`): a registry outside the angos upstream map hard-fails at image pull, with no direct-pull fallback. Chart images come from mapped registries, or the chart overrides to one carrying the same content (kyverno → ghcr.io: [policies README](../../manifests/bases/policies/README.md) `## kyverno`).
- **Adding an upstream** is a `registry_map` entry plus `terraform apply`: the apply recreates the angos container, the `platform-registry-data` cache volume persists, and ns-spelled and path-prefix-spelled requests share cache keys. The node machine config never changes, so no rebuild.
- **The volume is not terraform-idempotent.** `null_resource.registry_volume` (`registry/main.tf`) runs `docker volume create platform-registry-data` plus the chown to 65534 only at CREATE, and its static trigger never re-fires. If the volume is wiped (`docker system prune --volumes`, disk cleanup), `terraform apply` does not recreate it; the registry starts with an empty `/data` and silently re-downloads from upstreams. Fix by hand:

```
docker volume create platform-registry-data
docker run --rm -v platform-registry-data:/data busybox:1.37.0 chown -R 65534:65534 /data
terraform -chdir=cluster/local apply -replace=null_resource.registry_volume
```

- **Moving docker volumes between hosts root-owns the data** (volume tars, `docker run -v` copies, rsync of `/var/lib/docker/volumes`), bypassing the create-time chown. **Fingerprint**: the registry serves manifest GETs but 500s every cache-miss store with `create_dir_all /data/v2/blobs/...: Permission denied`, on the mirror path and node pulls alike. Fix: the `docker run … chown -R 65534:65534 /data` line above.
- **Scan verdicts come only from the referrers API** queried against the platform child manifest digest ([registry/README.md](../../cluster/local/registry/README.md) `## scanning`); a query against the tag's index digest returns an empty list and looks like a broken pipeline. The on-disk ref store (`/data/v2/ref/sha256/…/<repo>!r/` pointer files) is an internal index whose entries are 0-byte on healthy scans too, so never infer scan state from files on disk.
- **A completed scan flow** shows one scan job per cache-miss store (one per platform a node pulls), a SARIF referrer (`application/sarif+json`) with `io.angos.scan.critical/high/medium/low` annotations, and scanner memory peaking ~86MiB against its 768Mi limit during a postgres scan (idle 20MiB). Scanner mechanics: [scanner/README.md](../../cluster/local/scanner/README.md).
- **Trivy's DB** (~1.3GiB in `platform-scanner-cache`) downloads from upstream over the bridge attach: ipvlan has no egress, and a private-only attach's embedded DNS fails external lookups.

## Companions: the load LB

- **haproxy "All workers exited" with exit 137**: `docker inspect` shows `State.OOMKilled=true`, and haproxy logs `worker process unexpectedly died... exit-on-failure: killing every processes`, blaming its own bug. The OOM is a fact; the trigger may not be your traffic. `docker start cloud-test` (every `*.cloud.test` route is down until then; internal traffic is unaffected), then re-run the flow while watching `docker stats` before touching any limit. Healthy flows hold ~101-103MiB. Limit: [load/README.md](../../cluster/local/load/README.md) `### Sizing`; the companion budget: [cluster/local/README.md](../../cluster/local/README.md) `## cluster/local` `### Sizing`.
- **Self-recursion on an unmatched Host** floods the LB to OOM in seconds; the two 403 guards: [load/README.md](../../cluster/local/load/README.md) `## routing`. **Fingerprint**: self-sourced ESTABLISHED conns in `docker exec cloud-test netstat -tan` (the LB IP `10.0.64.1` on both ends) plus `Host=<unmatched>` entries in `docker logs cloud-test`. Observed: a virtual-host S3 PUT (`Host=backups.s3.cloud.test`) built ~25k conns at 400-600% CPU and host load 41 before the exit 137.
- **Template directives stay at column 0** ([load/README.md](../../cluster/local/load/README.md) `## load`). A `cloud-test` recreation also re-publishes its host ports (`:80`/`:443`/`:6443`/`:50000` on `127.0.0.1`), so watch for a stale binding after one.
- **A companion whose traffic profile changes needs its docker memory limit re-audited**, not just its pods: sustained S3 mirroring traffic OOM-killed the load LB at its TLS-termination-sized limit.

## Companions: rauthy

- **No shell** in the container: inspect with logs and the binary (`docker exec auth-cloud-test /app/rauthy --help`). Config is `/app/config.toml` plus `/app/bootstrap/*.json`; the strict parser and seed-on-create traps: [auth/README.md](../../cluster/local/auth/README.md) `## auth`.
- **Validation rules**: confidential client secrets are ≥64 chars and alphanumeric-only (the token endpoint rejects others); group ids are internally allocated, so `groups.json` never sets them; `groups` must be in the client's `default_scopes` or the claim never rides tokens; token algs are pinned `RS256` (the EdDSA default is unusable for the kube-apiserver).
- **`bootstrap.admin_email` renames the built-in admin during DB init, before `users.json` is read**: a `users.json` entry with the same email dies on the `users.email` UNIQUE constraint, so fixture users stay separate from the built-in admin.
- **Redirect URIs are exact-match, no wildcards**: kubelogin sends `redirect_uri=http://localhost:8000` (bare host, no path), and a `http://localhost:8000/*` shape 400s "invalid redirect uri" at the authorize step. Register the bare host in `clients.json`.
- **kubelogin's token cache is keyed by issuer + client-id, not user**: `~/.kube/cache/oidc-login/` holds one entry per issuer + client, so `admin` and `viewer` share it and the first fresh login wins (a "second" get-token call replays it with no browser flow). Delete the cache between identities, or mint per-identity tokens with `--token-cache-dir`, a kubelogin flag that belongs in the kubeconfig's `exec.args` (kubectl doesn't forward it). The SSO cookie on `auth.cloud.test` still decides who the browser flow logs in as; sign out or clear that site's cookies to switch users.
- **Tokens expire after `access_token_lifetime`** (1h, `clients.json`), and a refresh token doesn't survive an auth-container recreate (bootstrap is first-boot-only, container-layer data): after any `terraform apply -target=module.auth`, log in again in the browser.

## Verification beyond the skill

- **Encryption**: `kubectl exec -n kube-system ds/cilium -- cilium-dbg status | grep Encryption` → `Wireguard`.
- **Host API path**: `curl -skf --max-time 3 https://127.0.0.1:6443/version` → 401 (LB publisher alive); the kubeconfig server is `https://cmd.local.test:6443`, dnsmasq-resolved.
- **Browser paths**: `curl -s -o /dev/null -w '%{http_code}' http://mail.cloud.test` → 200 (s3 → 403, an auth challenge, also fine).
- **Companion TLS**: `https://mail.cloud.test` → 200 (s3 → 403; registry → 200); `openssl s_client -connect 127.0.0.1:443 -servername secrets.cloud.test` → TLSv1.3, chain verifying against `root_ca.crt`. For browser and curl convenience, trust `cluster/local/.temp/tls/root_ca.crt` on the host: `update-ca-certificates` on Linux; on macOS Keychain Access or `security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain <crt>`.
- **OpenObserve**: `kubectl -n observability get pods -l app.kubernetes.io/name=openobserve` → 1/1 Running and ingesting, with the Git-owned dashboards and alerts synced.
- **Velero**: `velero_backup_stale` fires after a rebuild until the first `pvcs` success (its `absent_over_time` arm); `velero backup create --from-schedule pvcs` clears it ([velero-backups.md](velero-backups.md) "Alerts").
- **Rauthy discovery**: an `http` issuer in the discovery doc means the `pub_url`/`proxy_mode` config is wrong.
- **OIDC mapping chain**: `admin@cloud.test` is in rauthy group `platform-admin`, which the `access/` ClusterRoleBinding maps to `cluster-admin`; `platform-view` maps to the built-in `view` RoleBinding in `default` (read everything except secrets). The exec plugin needs kubelogin ≥1.36 on the host (`aur/kubelogin` on Arch) and the root CA trusted. Browserless check: `kubectl auth can-i list pods -n default --as=u --as-group=platform-view` → yes. As `viewer`: `get pods -n default` → yes, `get nodes` → Forbidden.

## Terraform plan churn

Plans against the live cluster routinely show replacements, in-place updates, and drift on resources nobody edited: kreuzwerker/docker provider churn, not config drift. The verdict rule and the known shapes (all three can surface in one plan): the `terraform-churn` skill and [cluster/local/README.md](../../cluster/local/README.md) `## Terraform plan churn`.

## Daemon restart (no rebuild)

Restarting the docker daemon (or a host reboot, or per-container restarts) stops every container, nodes included, but wipes nothing: node state, etcd, PVCs, volumes, and the flux bucket live in `/var/lib/docker`, not in process memory. Skip destroy/apply and start the containers in dependency order:

```
docker start $(docker ps -a --format '{{.Names}}' | rg 'cloud-test$')        # companions first: dns + registry let the nodes boot clean
docker start $(docker ps -a --format '{{.Names}}' | rg '^ctrl-local-test')   # control plane (etcd)
docker start $(docker ps -a --format '{{.Names}}' | rg '^work-local-test')   # workers; -local-test is the cluster name
```

- Nodes rejoin and go Ready in ~1 min (kubelet restarts every pod in place), the sync container re-mirrors the bucket on startup, and the flux tree re-converges in ~2 min (`flux_wait 10`; a few kustomizations pending while workloads resettle is normal). `kubectl`/`talosctl` need no changes: container IPs are static from terraform.
- A worker `NotReady` past ~2 min is still booting Talos, not wedged; re-check before diagnosing.
- The daemon SIGKILLs containers on shutdown (exit 137): harmless.
- Node-pressure alerts that fire during heavy scan floods clear with the restart; when they recur, the lever is host and container sizing ([cluster/local/README.md](../../cluster/local/README.md) `### Sizing`).

## Node container dies mid-boot (no rebuild)

- **A single node container can exit 129 mid-boot outside any daemon restart**: `docker inspect` shows no `OOMKilled`, every other container stays up, and `docker logs` shows the failed Talos boot (kubelet: `failed to load kubelet config file /etc/kubernetes/kubelet.yaml: no such file`). Diagnose first (`docker inspect` for exit code and OOMKilled, `docker logs <container>`), then a plain `docker start`; state persists in volumes, and the next boot was clean in seconds. Don't jump to a rebuild.
- **Pods crash-looping during an apiserver outage self-converge**: with the ctrl container down, the datastores operators crash-looped on SA-token FailedMount (the kubeaccess proxy `127.0.0.1:7445` path) plus startup-probe kills, and all converged within ~15 min of the apiserver returning. A transient `GET /version → 401 Unauthorized` is an apiserver-still-warming race. Once the API is back, let the restart backoff run before diagnosing.

## Data implications

The wiped/surviving split: the skill. Four companion volumes survive a destroy (`platform-registry-data`, `platform-storage-data`, `platform-scanner-cache`, `platform-scanner-engine`; [cluster/local/README.md](../../cluster/local/README.md) `## cluster/local`). The rustfs container re-provisions idempotently against the existing buckets and the `flux` bucket re-populates via sync; if `platform-storage-data` itself was wiped, re-chown it to 10001 before the first write ([storage/README.md](../../cluster/local/storage/README.md)). OpenObserve's SQLite and WAL go with its PVC, and its Git-owned metadata re-syncs through the openobserve-sync Job.
