# Cluster rebuild (fresh bootstrap)

Tear the Talos-in-Docker cluster down and bring it back from terraform alone. Validated end-to-end 2026-09-05: the whole platform converges in **one shot, no manual intervention** — the bootstrap helm hooks create the pipeline's own Bucket + root Kustomization, and the flux tree takes it from there.

## Prerequisites

- Root CA must pre-exist at `cluster/local/.temp/tls/` (`root_ca.crt`/`root_ca.key`) — generated + host-trusted once with the `step` CLI (commands in the repo [README.md](../../README.md); `STEPPATH` points at `cluster/local/.temp/tls` via `.envrc`). Everything else is terraform-managed by the `cluster/local/certs/` module (hashicorp/tls): the intermediate CA (RSA 4096, signed by the root, 87600h) and the `*.cloud.test` wildcard leaf (ECDSA P384, 8760h) — no manual generation; lifetimes and subjects live in `certs/main.tf`. Outputs: `intermediate_ca_crt_path`/`intermediate_ca_key_path` (consumed by `secrets`) and `cloud_pem_path` (consumed by `load` for :443 TLS termination, cmdshift/platform#130 for the lifetime-alignment rationale)
- Nothing running that you care about — see data implications below

## Procedure

```
just cluster apply      # docker network, companions, talos nodes, kubeconfig (.temp/kubeconfig)
just bootstrap apply    # cilium + flux helm releases + the Bucket/root hooks (API-up gated)
```

`cluster apply` is **not** health-gated: it returns after the machine-config applies + bootstrap, with no node-health read. The `talos_cluster_health` gate added in cmdshift/platform#73 was removed as redundant (its "pending next-rebuild validation" question resolved by removal, not validation) — the cmdshift/platform#72 bootstrap API gate is the readiness gate: `bootstrap apply` blocks in plan until the kube API answers (below), so `cluster apply` needs no health wait of its own.

### Full destroy + recreate (worked example, 2026-09-07)

The two terraform modules are deliberately asymmetric: `cluster/local` (nodes + companions) has no destroy guards, while `cluster/local/bootstrap` (flux + Bucket/root hooks) carries `lifecycle.prevent_destroy` on the flux state — **`just bootstrap destroy` fails on purpose**. The rebuild flow replaces the cluster underneath the bootstrap state and lets `bootstrap apply` reinstall flux onto it:

```
just bootstrap destroy -auto-approve     # fails by design (prevent_destroy) — the plan
                                         # error ("Instance cannot be destroyed") IS the
                                         # guard, not a problem; skip straight to the next line
just cluster destroy -auto-approve       # ~1m; wipes PVCs; rustfs data persists on the
                                         # platform-storage-data volume (see Data implications)
just cluster apply -auto-approve         # ~1m; holds at the LB health gate, can hang at bootstrap — recovery below
just bootstrap apply -auto-approve       # ~90s incl. the API-up gate (cmdshift/platform#72);
                                         # blocks in plan polling the kube API until it answers
```

**The `cluster apply` hang recipe** (operator-verified): spawn it in the background, kill it after ~1 minute, then bootstrap straight away — the bootstrap apply readiness gate absorbs the API-up window (no manual wait). Details that bit the 2026-09-07 run:

- Non-interactive shells must pass `-auto-approve` — terraform's plan-approval prompt EOFs without a TTY (`error asking for approval: EOF`) and the recipe dies in 3s.
- Background with `just cluster apply -auto-approve > .agents/temp/cluster-apply.log 2>&1 &`, then `kill $PID` + `pkill -f "chdir=cluster/local apply"`.
- Poll before killing: this run the apply **finished on its own in 16s** (37 resources). Kill only if it's still running at ~60s.
- **Never kill it while `module.load.docker_container.load: Still creating…`** — that's the companion health gate (a cold apply holds there ~45s, ~57s total; `cluster/local/load/README.md`), not the bootstrap hang; an interrupted create leaves the LB tainted, and the replacement on the next apply is the stale-binding trap. Only a hang AT `talos_machine_bootstrap` gets the kill.
- The kill point is expected to be after resource creation — the plan is 37 to add (containers + talos nodes + kubeconfig); flux "reconciles the rest eventually".
- The root-CA step commands (README prerequisite above) are only needed if `cluster/local/.temp/tls/root_ca.{crt,key}` are missing (the path is under `cluster/local/.temp/`, NOT the repo root); intermediate + leaf regenerate via terraform.

The API-up window is now enforced by terraform itself (cmdshift/platform#72): the bootstrap module polls `${local.k8s_client_config.host}/version` with a CA-pinned `data "http"` readiness check (`request_timeout_ms = 3000`, `retry` 60 × 1s) gating `kubernetes_namespace_v1.flux_system` and `helm_release.cilium` (the flux release gates transitively) — `bootstrap apply` blocks in plan until the kube API answers, then applies; no blind sleep, no re-run (**nodes Ready ≠ API serving** is the poll's problem now, not the operator's). The gate is deliberately loose — any HTTP response over a CA-valid TLS handshake counts as ready (live unauthenticated probes return **401**, anonymous auth disabled — not the 403 the issue predicted), so it is robust to auth-policy changes across talos upgrades, and the CA pin already proves endpoint identity. Numbers: 60 × 1s ≈ 60s of refused-window budget, ~2× the observed 20-30s window — **PENDING validation of the live window on the next rebuild** (verified only at the extremes: healthy cluster plans instantly, `No changes`; closed port fails in ~2s, "giving up after 4 attempt(s): connection refused"). A hung connection — the stale-binding failure mode accepts then black-holes — costs +3s per attempt: worst case ~4m to a clear bounded error instead of an unbounded hang; if the gate times out, suspect the stale binding and run [the recovery below](#the-bootstrap-hang-stale-docker-port-binding-root-caused-2026-09-07-cmdshiftplatform4). Plan-time caveats from the same mechanism: on a down cluster `bootstrap destroy` fails at the data-source read before the `prevent_destroy` guard fires (same verdict — skip it anyway), and `terraform plan` polls ~60s before erroring.

### The bootstrap hang: stale Docker port binding (root-caused 2026-09-07, cmdshift/platform#4)

`talos_machine_bootstrap` used to "hang indefinitely" sometimes. The root cause is **not** the LB, a node race, or the network — it is the host port publisher going **stale after rapid container churn**: when a port-publishing container is destroyed and recreated within ~a minute, the host listener still ACCEPTS connections on 50000/6443 (SYN-ACK, ESTABLISHED) but black-holes the forward — no bytes reach the container. Container, node and everything else are perfectly healthy at that point.

The failure was first root-caused on the historical macOS/Docker Desktop host, where the black-hole lived in the Docker Desktop VM's `com.docker.backend` publisher path. OrbStack is the recommended macOS host (Docker Desktop remains supported, cmdshift/platform#173); this failure class is Docker-Desktop-specific, so on OrbStack treat it as historical context — but the failure shape (a published path that accepts and never delivers) is the reference for diagnosing any host→container publish-path wedge on any host.

The talos provider turns that into the hang: `talos_machine_bootstrap` silently retries every transport error for its **10-minute default create timeout** (final error: `rpc error: code = Unavailable desc = "transport: authentication handshake failed: context deadline exceeded"`). A fresh `terraform apply` right after a clean destroy rarely trips it; back-to-back churn (killed apply → destroy → apply) does. The failure mode is per-container, not per-port — the companions hit the same thing after a Docker daemon restart ([companion landmine below](#companions-the-caching-registry)).

The published API ports (6443/50000, host loopback only) live on the **load LB container** (`cloud-test`, the single unified haproxy — former external/internal/cmd haproxies folded in, cmdshift/platform#192), so a stale binding puts the recovery on that container — a restart is an LB blip, not a node reboot (the ctrl nodes keep running; connections through the LB drop and re-establish):

```
docker restart cloud-test                                     # re-establishes the binding
terraform -chdir=cluster/local apply -auto-approve            # only bootstrap + kubeconfig remain; ~seconds
```

**Diagnostics** (the evidence, if it recurs — the load container has a stats listener on :8404 but the container restart usually re-establishes the binding without it):

- `curl -skf --max-time 3 https://127.0.0.1:6443/version` from the host — hang/black-hole = dead binding; 401 = publisher alive (it can't 401 unless bytes reach the API server)
- **Isolate wiring from publisher** (2026-09-09, the local-test 80/443 wedge): if the container's own frontend answers from inside — `docker exec <container> sh -c 'printf "GET / HTTP/1.0\r\n\r\n" | nc -w3 127.0.0.1 <port>'` — the container wiring is proven and only the host→container published path is dead
- **The wedge can outlive container-level recovery** (seen on `local-test` 80/443 after the cmdshift/platform#70 rebuild, on the historical macOS host): `docker restart`, a terraform-recreate of the container, and a `docker network disconnect/connect` cycle each re-registered the binding (`docker port` correct, host TCP accepts, request bytes sent) but the forward stayed dead — while other containers on the same publisher served healthy forwards (6443 answered 401 throughout). Escalation ladder: container restart → terraform recreate → network reconnect → **docker daemon restart** (the rung that finally cleared it — container-level recoveries never did)
- **`SSL_ERROR_SYSCALL` is not a stale binding** (seen right after a ctrl-container restart, 2026-09-09): TCP connects but the TLS handshake fails with `SSL_ERROR_SYSCALL` while the API server boots (~60s) — publisher alive, API still coming up. A stale binding is a silent hang/timeout with no TLS stage at all. Don't restart twice based on the SSL_ERROR_SYSCALL state — wait out the boot.
- `lsof -nP -p <provider-pid> | rg 50000` — the provider's socket shows ESTABLISHED to `127.0.0.1:50000` while the node never logs the connection
- the API keeps serving kubelet traffic from inside the docker network meanwhile — internal traffic is unaffected, only the host→container published path is dead

**Mitigations now in the tree:** fail-fast `timeouts` on the bootstrap and kubeconfig resources in `nodes/main.tf` (10s each — the healthy path is sub-second; the hang surfaces as a real error in seconds instead of 10 silent minutes).

**Multi-ctrl ceiling:** the default is `ctrl_nodes = 1` (single-node etcd — cmdshift/platform#173; HA etcd's complexity and 3× apiserver overhead buy a testbed nothing). The knob exists and has flipped before: it was 1 on the original macOS/Docker Desktop host, 3 on the Linux host (cmdshift/platform#140 — install burst re-verified clean, ctrl CPU ≤26%), and back to 1. The historical macOS VM saturated at 3 nodes (175-200% CPU, etcd `request timed out` stalls) — that was a **host-machine CPU/IOPS limit, not a software defect**; when sizing ctrl-count up, re-verify the install-burst behavior on the target host.

Then watch convergence — **expect ~10 minutes**, progressing through the dependency chain in this order:

```
sources → crds → namespaces → security (tetragon) → autoscaling (vpa) → security-config
→ secrets → certificates → certificates-config
→ networking (cilium: the long pole; encryption = wireguard, cmdshift/platform#41)
→ flux → flux-config (adopts the Bucket + root) → policies
→ storage → datastores → access → observability → observability-config
→ backups → scanning
```

Nothing that runs pods starts before `security-config` (`dependency_audit` enforces it), so a stall in the first line holds the whole tree — check `security`/`autoscaling`/`security-config` first.

Watch convergence with `flux_wait` (interactive cap ~15) or `flux_wait -c` for an instant no-reconcile verdict; the triage if something stalls is [reconciliation-stuck.md](reconciliation-stuck.md):

```
kubectl -n flux-system get kustomizations
```

## Post-rebuild verification

| Check | Command | Expect |
|---|---|---|
| Kustomizations | `flux_wait -c` | exit 0, all Ready |
| HelmReleases | `kubectl get helmreleases -A` | all True (per-release: `helm_wait -c <ns> <name>`) |
| encryption | `kubectl exec -n kube-system ds/cilium -- cilium-dbg status | grep Encryption` | `Wireguard` (ztunnel removed with the 1.20.2 pin, cmdshift/platform#41) |
| flux-config adoption | `kubectl -n flux-system get kustomization local -o json --show-managed-fields` | `kustomize-controller` owns the spec |
| Velero BSL | `kubectl -n backups get bsl default` | `Available` |
| Rustfs buckets | `rustfs ls main/` | `flux`, `backups`, `openobserve` (auto-provisioned) |
| OpenObserve | `kubectl -n observability get pods -l app.kubernetes.io/name=openobserve` | 1/1 Running, ingesting; dashboards + 18 alerts synced by the `openobserve-sync` Job (check: `kubectl -n observability logs job/openobserve-sync` ends "sync complete", cmdshift/platform#206) |
| Alert delivery | mailpit at http://mail.cloud.test | watchdog heartbeat email present: `mailpit -s watchdog` lists it, `-b <id>` reads the body (always-firing detector — its silence is the broken-stack signal; delivery O2 → SMTP → mailpit, cmdshift/platform#206) |
| PolicyReports | `policy_report` | 0 failures |
| Host API path | `curl -skf --max-time 3 https://127.0.0.1:6443/version` | 401 (LB publisher alive; the kubeconfig server = `https://cmd.local.test:6443`, dnsmasq-resolved) |
| Browser paths | `curl -s -o /dev/null -w '%{http_code}' http://mail.cloud.test` | 200 (s3 → 403 = auth challenge, also fine) |
| Companion TLS | `curl -s -o /dev/null -w '%{http_code}' https://mail.cloud.test` | 200 (s3 → 403; registry → 200; `openssl s_client -connect 127.0.0.1:443 -servername secrets.cloud.test` → TLSv1.3, chain verifies against `root_ca.crt`) — trust the root CA on the host for browser/curl convenience: add `cluster/local/.temp/tls/root_ca.crt` to the host trust store (`update-ca-certificates` on Linux; Keychain Access / `security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain <crt>` on macOS) |
| Ingress | `curl -s -o /dev/null -w '%{http_code} loc=%header{location}' http://local.test` | **301** → `https://local.test:443/` (the redirect route; `server: envoy` header proves the Gateway path; 503 = haproxy backends down). `https://local.test` → **404** (no service routes; TLS passthrough to the Gateway) |
| Rauthy discovery | `curl -s https://auth.cloud.test/auth/v1/.well-known/openid-configuration` | 200; `issuer` inside must be exactly `https://auth.cloud.test/auth/v1/` — the apiserver flag exact-matches it **including the trailing slash** (http issuer means the `pub_url`/`proxy_mode` config is wrong, cmdshift/platform#154) |
| Kubelet-serving CSRs | `kubectl get csr` | **Pending until manually approved** — `kubectl get csr -o name \| xargs -I{} kubectl certificate approve {}`; nodes don't go Ready until this runs (re-confirmed on the cmdshift/platform#131 rebuild) |
| OIDC kubeconfig | `kubectl --kubeconfig .temp/kubeconfig-oidc get nodes` | Lists nodes (user `admin@cloud.test` is in rauthy group `platform-admin`, which the `access/` group's ClusterRoleBinding maps to `cluster-admin`, cmdshift/platform#91). The exec plugin needs kubelogin ≥1.36 on the host (`aur/kubelogin` on Arch) and the root CA trusted (prerequisite row above). Authorization check without a browser: `kubectl auth can-i list pods -n default --as=u --as-group=platform-view` → yes, `--as-group=platform-view ... get secrets` → no |
| OIDC viewer user | `kubectl --kubeconfig .temp/kubeconfig-oidc get secrets -n default` after logging in as `viewer`/`viewer123` | **Forbidden** (rauthy group `platform-view` → built-in `view` RoleBinding in `default` — read-everything except secrets; `get pods -n default` → yes, `get nodes` → Forbidden). Sign out of any prior Rauthy SSO session first — **the browser session silently completes the code flow as whoever is logged in** (the cache then replays that identity for every kubeconfig against the same issuer+client) |

**Landmine — kubelogin's token cache is keyed by issuer+client-id, NOT user** (cost 2 debugging rounds, cmdshift/platform#91): `~/.kube/cache/oidc-login/` holds one entry per issuer+client, so the `admin` and `viewer` identities share it — the first fresh login wins and the cache replays that token (even a "second" get-token call returns it without any browser flow). Fixes: delete `~/.kube/cache/oidc-login/` between identities, or mint per-identity tokens with `--token-cache-dir` (a **kubelogin** flag — it belongs in the kubeconfig's `exec.args`, not on `kubectl`; kubectl does not forward it) — and remember the SSO cookie on `auth.cloud.test` still decides who the browser flow logs in as (clear that site's cookies / sign out to switch users). Tokens expire after `access_token_lifetime` (1h in clients.json) and a refresh token does NOT survive an auth-container recreate (bootstrap is first-boot-only, container-layer data) — after any `terraform apply -target=module.auth`, re-login in the browser.

**Landmine — rauthy exact-matches redirect URIs, no wildcards** (cmdshift/platform#154): kubelogin sends `redirect_uri=http://localhost:8000` (bare host, no path) — keycloak's `http://localhost:8000/*` shape produces a 400 "invalid redirect uri" at the authorize step. Register the bare host in `clients.json` (a path URI never gets requested).

**First-converge races (expected, all self-heal in seconds-to-minutes; verified again 2026-09-09):** the ClusterIssuer/`intermediate-ca` can flip Failed→Ready within ~10s (the issuer is evaluated before the CA secret exists); the cnpg-crds kustomization can show `Source is not ready` for one poll window; kyverno's first image pulls may take a retry round. No manual action — verify convergence at the end. (No fresh-boot velero alert to expect: `velero_backup_stale` can't fire before the first fully successful backup — its absence arm is gone, cmdshift/platform#231 — so check the first nightly run's outcome by hand.)

## Companions: the caching registry

`just cluster apply` brings up the out-of-cluster companions too, including the **pull-through image cache** (`registry-cloud-test`, terraform module `cluster/local/registry/`). The other companions ride the same pattern: rauthy (`auth-cloud-test`, module `cluster/local/auth/`, `auth.cloud.test`) — the OIDC issuer for the kube-apiserver (cmdshift/platform#154, replacing keycloak), wired via `cluster.apiServer.extraArgs` in `nodes/templates/cluster.tftpl.yaml` and a second kubeconfig `.temp/kubeconfig-oidc` (kubelogin exec plugin; post-rebuild verification rows above). Its memory sizing and landmines:

- **angos** (`ghcr.io/project-angos/angos`) serves `registry.cloud.test` and fronts the upstream map in `registry/locals.tf` (docker.io, gcr.io, public.ecr.aws, registry.k8s.io, ghcr.io, quay.io, mcr.microsoft.com, us-docker.pkg.dev, reg.kyverno.io). Pinned at **1.8.0** — the release that made the final image non-root (`USER 65534`; 1.7.1 ran as root) and added vulnerability scanning; **bump the registry pin and the scanner `-trivy` pin in lockstep** (`registry/data.tf` ↔ `scanner/data.tf`, cmdshift/platform#102)
- **rauthy landmines** (cmdshift/platform#154): the container has **no shell** (`sh` exec fails — distroless-style image); inspect via logs and the CLI binary (`docker exec auth-cloud-test /app/rauthy --help`). Config is `/app/config.toml` (template `auth/templates/rauthy.tftpl.toml`) + `/app/bootstrap/*.json` — **strict parser: an unknown key or wrong type panics at boot**; validate fields against the 0.36 reference config before adding one. Validation rules that cost rounds: confidential client secrets ≥ 64 chars **and alphanumeric-only** (token endpoint rejects others); group ids are internal-allocated (don't set them in groups.json); `groups` must be in the client's `default_scopes` or the claim never rides tokens; token algs pinned `RS256` (EdDSA default is unusable for the kube-apiserver); `bootstrap.admin_email` renames the built-in admin during DB init **before** users.json is read — a users.json entry with the same email dies on the users.email UNIQUE constraint (keep the built-in at admin@localhost, fixture users separate). Sizing 256Mi start-then-audit (keycloak needed 3Gi for the JVM import burst — the entire motivation for the swap)
- **the trivy scan companion** (`scanner-cloud-test`, terraform module `cluster/local/scanner/`): `angos:1.8.0-trivy` serving `scanner.cloud.test` through the generic haproxy `cloud` frontend + maps (the external `defaults` timeouts are 630s — scan POSTs wait silently for minutes; see the ARCHITECTURE.md decision record for the cluster-wide-timeout tradeoff). Every `scan = true` repo (all 9) enqueues a job per **client-resolved** image-manifest cache-miss store — one per platform a node actually pulls; SARIF reports land as OCI referrers (`application/sarif+json`, referrers API + angos UI Vulnerabilities tab); already-cached images are never re-scanned (no `angos reconcile scan` backfill by design). Trivy's own DB (~1.3GiB in the `platform-scanner-cache` volume) downloads from upstream over the **bridge** attach — ipvlan has no egress, and the private-only shape's embedded DNS fails external lookups
- every Talos node's containerd runs a **single wildcard mirror** (`RegistryMirrorConfig name: "*"` in `nodes/templates/registry-mirror-config.tftpl.yaml`): requests keep the original `/v2/` path (no overridePath) and carry the upstream host as the OCI Registry Proxying `?ns=` parameter, which angos resolves via each `[repository]`'s `namespace =` declaration — after a first fetch, node image pulls never leave the docker network (this is why rebuilds are fast). **Adding an upstream registry is a `registry_map` entry + `terraform apply`** — the apply recreates the angos container, the `platform-registry-data` cache volume persists, and ns-spelled and path-prefix-spelled requests share the same cache keys. No rebuild: the node machine config never changes
- **the wildcard is strict** (`skipFallback: true`): any registry not in the angos upstream map **hard-fails at image pull** — there is no silent direct-pull fallback (the old per-registry-map behavior). Chart images must come from mapped registries, or the chart overrides to one that carries the content (kyverno → ghcr.io is the worked example: rationale in `manifests/bases/policies/kyverno-values.yaml`)
- - the cache persists in the **`platform-registry-data`** docker volume (mounted at `/data`)

**Landmine — the volume is not terraform-idempotent.** The `null_resource` in `registry/main.tf` runs `docker volume create platform-registry-data` (+ a chown to 65534 — angos is non-root since 1.8.0, and a fresh volume's root dir is root-owned by default) only at CREATE; its trigger is a static string that never re-fires. If the volume is wiped (`docker system prune --volumes`, disk cleanup), `terraform apply` will **not** recreate it — the registry container just starts with an empty `/data` (silent: images re-download from upstreams, nothing errors). Fix by hand, then recreate the container:

```
docker volume create platform-registry-data
docker run --rm -v platform-registry-data:/data busybox:1.37.0 chown -R 65534:65534 /data
terraform -chdir=cluster/local apply -replace=null_resource.registry_volume
```

**Landmine — the create-time chown does not survive a volume migration between machines** (cmdshift/platform#102). Moving docker volumes between hosts (docker volume tars, `docker run -v` copies, rsync of `/var/lib/docker/volumes`) root-owns the moved data: `platform-registry-data` arrived with `/data/v2` owned by `root:root` while angos 1.8.0 runs as 65534 (`USER 65534` since 1.8.0) — reads still served, but every cache-miss store failed with 500 `create_dir_all /data/v2/blobs/...: Permission denied`, on the mirror path and node pulls alike. The `null_resource.registry_volume` chown (above) only runs at volume CREATE, so a migrated volume bypasses it entirely. Symptom fingerprint: registry serves manifest GETs but 500s the blob PUTs with `create_dir_all … Permission denied`. Fix is the same one-time chown as the wiped-volume recovery:

```
docker run --rm -v platform-registry-data:/data busybox:1.37.0 chown -R 65534:65534 /data
```

**Landmine — SARIF referrers attach to the platform CHILD manifest digest, not the tag's index digest** (cmdshift/platform#102). A scan verification against `GET /v2/<repo>/referrers/<index-digest>` — the digest the tag resolves to — returns an empty manifests list and looks like a broken pipeline even though the scan succeeded: the referrer is attached to the digest the pulling client resolved, i.e. the amd64/linux child manifest inside the OCI index. Always resolve the platform-specific child manifest first, then query the referrers API against that digest. Related trap: the on-disk ref store (`/data/v2/ref/sha256/…/<repo>!r/` pointer files) is an internal index — its entries are 0-byte on healthy scans too, so never infer scan success or failure from files on disk; the referrers API (against the child manifest digest) is the only verdict. For evidence of a *completed* scan flow end-to-end: one scan job per cache-miss store, SARIF referrer (`application/sarif+json`) with severity annotations (`io.angos.scan.critical/high/medium/low`), and scanner memory peaking ~86MiB against its 768Mi limit during a real postgres scan (idle 20MiB) — verified as the cmdshift/platform#102 cluster-side acceptance.

**Triage — companion haproxy "All workers exited" with exit 137** (cmdshift/platform#102). If `cloud-test` goes down mid-traffic and `docker inspect` shows `State.OOMKilled=true` (exit 137, haproxy logs `worker process unexpectedly died... exit-on-failure: killing every processes`), the container hit its memory limit — the same limit all haproxies/coredns/mailpit carry (the [ARCHITECTURE.md memory budget](../../cluster/local/ARCHITECTURE.md)); haproxy's own log blames a haproxy bug, so OOM is a fact but the trigger may not be your traffic. Sequence: `docker start cloud-test` (every `*.cloud.test` route is down until then — internal traffic is unaffected), re-run the flow while watching `docker stats` before touching any limit. Hit live once during the cmdshift/platform#102 acceptance (scan POST already accepted, scan completed anyway); healthy reruns held ~101-103MiB steady through the same flow. The limit is now 512Mi on the unified `load` container (cmdshift/platform#149 bumped the external haproxy 256→512 after sustained S3 mirroring OOM'd 256M; whether it needs more is an open sizing question).

**Landmine — haproxy self-recursion on an unmatched Host: self-flood to OOM in seconds** (cmdshift/platform#94). The shared backend routes by Host header via `set-dst var(txn.host),map(hosts.map)` with `server clear 0.0.0.0:0` — **`set-dst` no-ops when the map misses, leaving dst = haproxy itself**, so each request re-enters the frontend and recurses. Hit live: a talos-backup PUT with `Host=backups.s3.cloud.test` (virtual-host S3 spelling from an old image tag) self-flooded ~25k established conns, pegged haproxy at 400-600% CPU, and OOM-killed the container (exit 137, load 41 on the host, every `*.cloud.test` route down). Fingerprint: self-sourced ESTABLISHED conns in `docker exec cloud-test netstat -tan` (`10.0.128.1:80 → 10.0.128.1:80`) + `Host=<unmatched>` entries in `docker logs cloud-test`. Defense-in-depth in the `load` template: the web frontends match only known Hosts (`is_local`/`is_cloud` ACLs, `default_backend http_reject_backend` = explicit 403 fail-closed reject, plus the 403-deny on map miss in `cloud_backend`) — a map miss fails fast instead of looping (a 4xx, so clients don't retry); a new `*.cloud.test` name goes into the `hosts` map via the companion `services` map in `conf/outputs.tf`, never bypass the guard.

**Landmine — `--oidc-ca-file` without `cluster.apiServer.extraVolumes` crash-loops the apiserver with NO container logs** (cmdshift/platform#131, cost 2 debug rounds + a rebuild). The OIDC CA is a machine.files-planted cert (ctrl-only patch in `nodes/templates/ctrl.tftpl.yaml`, `/var/etc/oidc/ca.crt`; `base.tftpl.yaml` is deliberately not extended — workers never validate `auth.cloud.test`), but the kube-apiserver static pod renders a **fixed hostPath set**: without `cluster.apiServer.extraVolumes` (hostPath/mountPath/`readonly` — Talos field names, NOT containerPath/readOnly) the apiserver container cannot see the CA file and exits at OIDC init within seconds. Symptom fingerprint: etcd healthy, the apiserver static pod shows "rendered", every StartContainer fails, and `--oidc-ca-file` is the only new path in the args — **`talosctl logs -k` never catches the container alive** (no logs is itself the clue; don't burn rounds grepping logs that will never exist). Diagnosis trick that cracked it: preview the RENDERED machine config — `terraform state pull` → extract `data.talos_machine_configuration.ctrl.machine_configuration` → `yaml.safe_load_all` (multi-doc: the config patches append separate docs) — and check the apiserver's volumes/mounts. Same strict-decoder family as the audit-policy landmine (cmdshift/platform#90): validate any new field against the on-cluster Talos version's machine-config schema.

**Triage — etcd stuck "Preparing"/"waiting to join" after a machine-config apply** (cmdshift/platform#131): applying the OIDC config mid-boot restarted the apiserver while etcd was still forming; the node recovered only to crash-loop the apiserver again (the extraVolumes landmine above), and the wedge did not self-heal. Resolved by full destroy/apply. Etcd disaster recovery on a partially-formed cluster remains a known open gap — don't sink time into surgical recovery; the rebuild is the procedure.

**Landmine — haproxy template directives stay at column 0.** The `~}` trim markers in `load/templates/haproxy.tftpl.cfg` (same template class as the deleted external one) eat the newline after the tag; indenting `%{ for %}` / `%{ endfor ~}` renders a dangling whitespace line at EOF that haproxy treats as fatal truncation ("Missing LF on last line") — the container crash-loops with every `*.cloud.test` route down, internal traffic included (hit while wiring the scanner through the old external template, cmdshift/platform#102; nothing about the haproxy image changed — the template's directives were simply column-0). A `cloud-test` recreation also re-publishes its host ports (`:80`/`:443`/`:6443`/`:50000` on `127.0.0.1`) — the stale-binding watch in the host path section below applies.

**Node machine config changes need a full rebuild again** (cmdshift/platform#140 — re-supersedes the cmdshift/platform#73 apply path). The `talos_machine_configuration_apply` resources from cmdshift/platform#73 were REMOVED from `nodes/main.tf`: they were pulled experimentally to boot nodes configless (maintenance mode), and provisioning through the cmd LB's leastconn balance fails **nondeterministically** against a mixed configured/maintenance backend pool — worker applies got `certificate signed by unknown authority` (the LB routed CA-verified TLS to a still-maintenance node presenting its self-signed cert) and bootstrap got `bootstrap is only available on control plane nodes`. USERDATA + `lifecycle { ignore_changes = [env] }` are restored (with USERDATA the applies were converge no-ops at first boot anyway, so the resources were deleted outright). The transferable rule: **a maintenance-mode node's apid is unauthenticated/self-signed — any leastconn LB in front of a mixed configured/maintenance backend pool breaks CA-verified provisioning; USERDATA is what makes the LB shape safe in this repo.** So: editing a machine-config template = full rebuild.

- Registry-map changes remain companion-side config only (angos container recreate) — no node machine config involved, immune by design.

**Host → companion path:** `*.cloud.test` names resolve to `127.0.0.1`, which lands on the load container's port publisher. If host curls to mail/secrets/s3 hang while the cluster itself works (check `docker logs cloud-test` — internal traffic is unaffected), `docker restart cloud-test` re-establishes the binding (hit 2026-09-07 on macOS/Docker Desktop, where the VM publisher is the flakier path).

## Terraform plan churn

Plans against the live cluster routinely show replacements, in-place updates, and drift on resources nobody edited — churn from the kreuzwerker/docker provider's internals (arbitrary ordering, block re-serialization, usually after a provider version change), not config drift. The verdict rule: **read the diff, not the action verb** — values identical on both sides (or the old side `(known after apply)`) means churn, safe to apply through; any meaningful value differing means stop and diagnose. The known shapes and the not-safe-to-ignore list live in the `terraform-churn` skill (provenance: cmdshift/platform#102, whose apply surfaced the full set in one plan — a `docker_image` replacement that was pure state bookkeeping, a rewritten `.temp/talosconfig`, and identical `networks_advanced` blocks removed and re-added with `gw_priority = 0` newly serialized).

## Daemon restart (no rebuild)

Restarting the docker daemon (no rebuild) stops **all** containers — the Talos nodes included — but wipes nothing: node state, etcd, PVCs, volumes and the flux bucket all persist in volumes/disks, not in process memory. The containers' data lives in `/var/lib/docker` on the host, and a `systemctl restart docker` (or per-container restarts, or a host reboot) does not wipe it. Full destroy/apply is NOT needed; restart the containers in dependency order:

```
# companions first — dns + registry are what the nodes need to boot clean
docker start $(docker ps -a --format '{{.Names}}' | rg 'cloud-test$')
# control plane (etcd) via the load LB, then workers — the
# -local-test suffix is the cluster name, so match the name pattern
docker start $(docker ps -a --format '{{.Names}}' | rg '^ctrl-local-test')
docker start $(docker ps -a --format '{{.Names}}' | rg '^work-local-test')
```

Validated 2026-09-07 across a docker daemon restart: nodes rejoin and go Ready in ~1 min (kubelet restarts all pods in place), the sync container re-mirrors the bucket on startup, and the flux tree re-converges in ~2 min (`flux_wait 10`; a few kustomizations pending while workloads resettle is normal). `kubectl`/`talosctl` need no changes — the container IPs are static from terraform. A worker stuck `NotReady` past ~2 min is still booting Talos, not wedged — re-check before diagnosing. Verify with the post-rebuild table above.

Note: the docker daemon kills containers with SIGKILL (exit 137) on shutdown — harmless. And the node alerts (DiskIO/PageFaults) that fire during heavy scan floods **clear with the restart**; the budget lever when they recur is host/container sizing (see the ARCHITECTURE.md memory budget).

## Node container dies mid-boot (no rebuild)

**A single node container can die mid-boot with exit 129 outside any daemon restart** (cmdshift/platform#219 session): `docker inspect` shows no `OOMKilled` and every other container stays up — the Talos boot attempt itself failed (kubelet: `failed to load kubelet config file /etc/kubernetes/kubelet.yaml: no such file`) and the container exited. Recovery is the same plain `docker start` as the daemon-restart section above — node state persists in volumes/disks, not in process memory — and the next boot was clean in seconds once the kubelet config file was present. Diagnose before restarting (`docker inspect` for exit code + OOMKilled flag, `docker logs <container>` for the boot failure); don't jump to a rebuild.

**Pods crashlooping during an apiserver outage self-converge — wait out the backoff before intervening** (same incident): with the ctrl container down, the datastores operators (cloudnative-pg, strimzi-cluster-operator, valkey-operator) crashlooped on SA-token FailedMount (the kubeaccess proxy 127.0.0.1:7445 path) plus startup-probe kills — and all three converged on their own within ~15min of the apiserver returning, with no manifest action. Strimzi's transient `GET /version → 401 Unauthorized` during recovery was an apiserver-still-warming race; the next backoff succeeded. An outage-window crashloop is not a workload fault: once the API is back, let the restart backoff run before diagnosing anything.

## Data implications

A full destroy/apply wipes everything not in the local manifests **except** the two docker volumes that outlive the terraform state: the registry's `platform-registry-data` (image cache) and storage's `platform-storage-data` (all rustfs buckets — S3 data survives the rebuild).

Wiped and re-created:
- rustfs (`storage-cloud-test`) container — the volume's contents persist, and the entrypoint provisions idempotently against the existing buckets; the `flux` bucket re-populates via the sync container. (Note the registry landmine in [rustfs-operations.md](rustfs-operations.md): the `null_resource` chown only fires at volume CREATE — if the volume itself was wiped rather than the container, re-chown to 10001 by hand before first write)
- local-path PVCs and anything on them (openobserve's SQLite/WAL — metadata is wiped with the PVC and re-syncs via the openobserve-sync Job on the next reconcile — cmdshift/platform#206; velero restores re-create the rest)

If a rebuild stalls partway: [reconciliation-stuck.md](reconciliation-stuck.md) for kustomization failures, [pipeline-wedged.md](pipeline-wedged.md) if manifests stop applying.

---

*Agent entry point: the `cluster-rebuild` skill in `.agents/skills/cluster-rebuild/`.*
