# cluster/local

Terraform/docker side of the local test cluster: networks, companions, Talos node containers, and bootstrap. Grep `^## <module>` here for the modules without their own README (`conf`, `net`, `certs`, `dns`, `images`, `mail`), or in the module's README: [auth](auth/README.md) (rauthy OIDC), [bootstrap](bootstrap/README.md) (cilium + flux install, second root), [load](load/README.md) (haproxy LB, health gate), [nodes](nodes/README.md) (machine config, kubeconfig endpoint), [registry](registry/README.md) (angos cache, push identity), [scanner](scanner/README.md) (trivy), [secrets](secrets/README.md) (secrets-server payloads), [storage](storage/README.md) (rustfs), [sync](sync/README.md) (manifests mirror). Rebuild procedure: the `cluster-rebuild` skill and [runbooks/local/cluster-rebuild.md](../../runbooks/local/cluster-rebuild.md). [ARCHITECTURE.md](ARCHITECTURE.md) is the human-facing topology overview; agents use the sections here.

## cluster/local

### Traps

- **Published host ports go stale after rapid container churn.** When a port-publishing container is destroyed and recreated within about a minute, the host listener still accepts connections but black-holes the forward; the container and nodes stay healthy. All four published ports (`:80`/`:443`/`:6443`/`:50000`) live on the load LB container `cloud-test`. Diagnose with `curl -skf --max-time 3 https://127.0.0.1:6443/version` (hang = dead binding; 401 = publisher alive). Recover with `docker restart $(docker ps -q --filter name=cloud-test)`, then re-apply (only bootstrap + kubeconfig remain, seconds). Restarting the LB is not a node reboot: it drops its connections and the ctrl nodes keep running. The bootstrap/kubeconfig resources carry 10s create timeouts, so the hang surfaces as a fast error, not a wedge. The companion `cloud-test` restart note in the rebuild runbook has the same shape.
- **Companion volumes survive destroys.** The `null_resource` local-exec volumes have no destroy step: `platform-registry-data` (angos cache), `platform-storage-data` (rustfs data), `platform-scanner-cache`, and `platform-scanner-engine`. All other companion state is disposable, including rauthy's container-layer data. Registry and storage landmines: the rebuild runbook.

### Facts

- **Two roots**: `just cluster apply` (this directory: certs, networks, companions, nodes, kubeconfig/talosconfig in `.temp/`), then `just bootstrap apply` ([bootstrap/README.md](bootstrap/README.md)). The cluster root is not health-gated; the bootstrap root's apiserver readiness poll is the gate. The bootstrap root carries `prevent_destroy`, so `just bootstrap destroy` always fails.
- **Hosts**: Linux with Docker Engine, or macOS with OrbStack (recommended) or Docker Desktop. Host setup (dnsmasq `*.test` → `127.0.0.1`, root CA): the root README.
- **Module order** (`main.tf` `depends_on`): `nodes` after `certs` + `registry`; `secrets` after `certs`; `images` after `registry` + `load`; `sync` after `storage` + `load`; `load` after `certs` only.

### Sizing

- Every container carries a docker `memory` limit with swap disabled (`memory_swap = memory`), except storage (uncapped; [storage/README.md](storage/README.md)). Limits: ctrl 6Gi, work 8Gi ×2, registry 1Gi, scanner 768Mi, load 512Mi, auth/dns/mail 256Mi, secrets/sync 64Mi.
- **Limits bound host RAM, not the scheduler.** Each kubelet advertises the host's full `/proc/meminfo` as capacity, so breaching a limit OOM-kills that node container (node reboot, flux re-converges), and node-memory alerts lag real pressure.
- A companion whose traffic profile changes gets its docker limit re-audited like any pod.

## conf

### Traps

- **A new HTTP companion needs two entries**: a `services` map entry (hostname, private IP, port) in `conf/outputs.tf`, and the module's line in the `hosts` map of the `load` module call in `cluster/local/main.tf`. The LB then routes, aliases, and health-gates it; a name missing from the map gets a 403 ([load/README.md](load/README.md)).
- **The `buckets` list** (`flux`, `backups`, `openobserve`) feeds the storage container; changing it recreates that container ([storage/README.md](storage/README.md)).

### Facts

- **Addresses** (ipvlan `10.0.0.0/8`): ctrl `10.0.16.0/24` (`ctrl_nodes`, default 1, must be odd), workers `10.0.32.0/24` (`work_nodes`, default 2), load LB `10.0.64.1` (`local_cidr`), companions `10.0.128.0/24`: dns `.1`, secrets `.2`, storage `.3`, registry `.4`, mail `.5`, auth `.6`, scanner `.7`, sync `.8`.
- **Names**: services are `<service>.cloud.test` (`s3`, `storage`, `secrets`, `registry`, `smtp`, `mail`, `auth`, `scanner`); containers are `<module>-cloud-test`; the LB is `cloud-test`. `cmd.local.test`, `local.test`, and `*.local.test` all resolve to the LB.
- **Versions**: `k8s_version` and `talos_version` defaults live in `conf/variables.tf`.

## net

### Facts

- Two docker networks: `<cluster>-internal` (ipvlan L2, `10.0.0.0/8`, gateway `10.0.0.1`) carries every static IP, and `<cluster>-bridge` exists only for NAT'd outbound internet, because ipvlan has no egress path and no host port mapping. The bridge carries no static IPs. The load LB's published ports are the only host route into the ipvlan network.

## certs

### Traps

- **The root CA must pre-exist** at `cluster/local/.temp/tls/` (`root_ca.crt`/`root_ca.key`), generated and host-trusted once with the `step` CLI (root README; `.envrc` points `STEPPATH` there). `secrets` and `nodes` read `root_ca.crt` with `file()`, so a missing root CA fails the plan.

### Facts

- The module (hashicorp/tls) generates the intermediate CA (RSA 4096, 87600h, signed by the root) and the `*.cloud.test` wildcard leaf (ECDSA P384, 8760h); lifetimes and subjects live in `certs/main.tf`. Outputs: `intermediate_ca_crt_path`/`intermediate_ca_key_path` (consumed by `secrets`) and `cloud_pem_path` (cert + intermediate + key, consumed by `load` for `:443`).

## dns

### Facts

- A coredns companion (`10.0.128.1`, 256Mi) serves one `.:53` block: a `hosts` block maps the LB IP `10.0.64.1` to the cmd hostname, `local.test` + `*.local.test`, and `cloud.test` + `*.cloud.test`, then `fallthrough` to `forward . 1.1.1.1 1.0.0.1` with `cache 30` (`dns/templates/Corefile.tftpl`).
- Pod DNS: kube-dns → Talos hostDNS (`forwardKubeDNSToHost`) → coredns. Companion containers resolve service names through docker's embedded DNS, because the load LB carries every companion hostname as a network alias.

## images

### Traps

- **Pushes ride the LB, so `images` depends on `load`.** `docker_registry_image` pushes `registry.cloud.test/platform/*` through the LB, and the `load` resource completes only once every HTTP companion answers non-5xx. Without that gate a cold-start push hits `Bad Gateway` from a registry container that exists but isn't listening. Gate mechanics, the taint-on-timeout trap, and its `untaint` recovery: [load/README.md](load/README.md).
- **The push identity is `platform`** (Basic auth), with its credential from `password_argon2` in `registry/main.tf`. The argon2 params are pinned and the hash regenerates only on create: [registry/README.md](registry/README.md).

### Facts

- Build contexts live in `cluster/images/<name>/`. The `platform` registry namespace carries a scan policy, so every push lands with a SARIF report.

## mail

### Facts

- mailpit (`10.0.128.5`, 256Mi) is the alert sink: SMTP `smtp.cloud.test:1025`, reached from the cluster through the LB's private-IP `:25` passthrough ([load/README.md](load/README.md)); web UI at http://mail.cloud.test (`:8025`).

## Terraform plan churn

### Traps

- **kreuzwerker/docker provider churn** (arbitrary ordering and re-serialization in the provider internals) shows up as replacements or in-place updates on resources no edit touched. Verdict rule: read the diff, not the action verb. Identical values on both sides = churn, apply through; any meaningful value differing = stop. Procedure: the `terraform-churn` skill.
