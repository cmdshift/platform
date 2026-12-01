# load

The unified haproxy LB: container `cloud-test` at `10.0.64.1` (`local_cidr`). Sections: `## load` (container, ports, sizing), `## routing` (maps, TLS, reject), `## health gate` (the companion wait).

## load

### Traps

- **It is the only host route into the ipvlan network.** It publishes `:80`/`:443`/`:6443`/`:50000` on host loopback `127.0.0.1` (not LAN-reachable). ipvlan L2 has no NAT'd egress and no host port mapping; the LB's bridge attachment is for outbound internet only. A rapid destroy/recreate of this container is the stale published-port trap ([cluster/local/README.md](../README.md) `## cluster/local`).
- **Keep the template's closing directives at column 0.** An indented `%{ for }`/`%{ endfor ~}` before EOF renders a dangling whitespace line that haproxy treats as fatal truncation (`Missing LF on last line`): the container crash-loops and every `*.cloud.test` route is down.

### Facts

- **`:6443` / `:50000`**: mode-tcp frontends (leastconn, `tcp-check`) over the ctrl backends, for kube-apiserver and talos apid. `cmd.local.test` resolves to the LB through the coredns `hosts` block and host dnsmasq.
- **`:80` / `:443`**: web frontends for both the `*.cloud.test` companions and the local cluster names (`local.test`/`*.local.test` → Gateway nodePorts 30080/30443 on the workers only, where the Gateway's listeners bind). An `is_local`/`is_cloud` ACL pair routes each Host/SNI.
- **`:8404`**: haproxy stats UI (`/stats`), not host-published.
- **SMTP passthrough**: a mode-tcp frontend on the private IP (`10.0.64.1:25`, no host publish) forwards raw TCP to every `smtp*`-named service port (mailpit `:1025`), matched from the same `hosts` variable. It is the only backend that skips the HTTP maps; O2 alert delivery uses it.
- The image is `haproxytech/haproxy-docker-alpine` (`load/data.tf`); config is `templates/haproxy.tftpl.cfg`.

### Sizing

- **Memory 512Mi.** 256Mi was OOM-killed (exit 137) by sustained S3 mirroring traffic through the `s3.cloud.test` frontend.

## routing

### Traps

- **The 403 on an unknown Host is load-bearing.** `cloud_backend` routes with `set-dst` from `hosts.map`, and a map miss no-ops, leaving dst = haproxy itself: the request re-enters the frontend in infinite self-recursion until the container is OOM-killed (observed: 25k self-connections, exit 137). Two guards fail closed: `cloud_backend` denies a `*.cloud.test` Host missing from the map with 403, and `default_backend http_reject_backend` returns 403 for any Host outside both zones. `:443` rejects unknown SNI outright. If a new `*.cloud.test` name 403s, add it to the `hosts` map in `cluster/local/main.tf` (and its `services` entry in `conf/outputs.tf`); never bypass the reject.
- **A request head stalling past the inspect delay passes through unrouted.** `web_frontend` holds a head for `tcp-request inspect-delay 15s` (raised from 5s); a head that hasn't produced a parseable Host when the delay expires is passed to `default_backend http_reject_backend`, which answers bare-text `Forbidden` — the S3 LIST failure class that killed long `s3.cloud.test` walks under listing storms (stalls cluster at the old 5s delay; 15s covers observed TCP retransmit sequences). Residual >15s stalls still misroute (rare, concurrent clients only). Rejects and the benign ~5m flux Bucket-poll 403s are indistinguishable in LB logs — the `http_reject_backend` `hrsp_4xx` stats delta (`docker exec cloud-test wget -qO- 'http://127.0.0.1:8404/stats;csv'`) is the discriminator. Host-less plain HTTP (e.g. a bare `GET /`) waits out the ~15s delay and then 403s.
- **The local `:443` path is pure TCP passthrough** (`local_tls_backend`, `mode tcp`): the Gateway terminates TLS. `mode http` there mangles the ClientHello (`tlsv1 alert protocol version` from curl).

### Facts

- **Maps**: `templates/hosts.tftpl.map` and `ports.tftpl.map` render the `hosts` variable (fed from the per-companion `services` maps in `conf/outputs.tf`) into Host → backend IP and Host → backend port. Backends stay plain HTTP; consumers see every cloud endpoint on `:80`.
- **Cloud TLS**: `:443` terminates on the cloud path through an SNI-selected loopback HTTP listener (`127.0.0.1:8443`, PROXY protocol) carrying the `*.cloud.test` wildcard leaf, uploaded as `cloud.pem` (cert + intermediate + key from the `certs` module's `.temp/tls/cloud.pem`).
- **HTTPS redirect**: on `:80`, a `Mozilla/5.0` user agent with `is_cloud` gets a 301 to https. Machine traffic stays on `:80` (S3 clients, containerd, ESO never upgrade). Non-browser local-name traffic rides `:80` to the Gateway's HTTP listeners.
- **Aliases**: the container's docker network aliases carry every companion hostname, so peer containers resolve `*.cloud.test` through docker's embedded DNS.

## health gate

### Traps

- **Targets are the companions, never the ctrl/work backends.** The talos bootstrap reaches the apiserver/apid through this LB, so gating on the nodes would deadlock the apply. For the same reason `load` has no `depends_on` on the companion modules: the container serves immediately and only the terraform resource waits; delaying its creation would race the bootstrap's 10s timeouts.
- **A wait timeout taints the container** (kreuzwerker records the failed create), and the next apply replaces it, which is the stale published-port trap. Fix the unhealthy companion, then run `terraform -chdir=cluster/local untaint module.load.docker_container.load` instead of letting it churn. Never kill a cold apply during `module.load.docker_container.load: Still creating…` (~45s): an interrupted create taints it too.

### Facts

- The docker healthcheck (`scripts/healthcheck.sh`) probes every non-SMTP service in the `hosts` variable directly (`http://<private_ip>:<port>/`, busybox `wget -S`, 2s per target). It is healthy only when each answers 1xx–4xx: 4xx counts as serving (S3, scanner, and secrets answer `/` with 403/404); 5xx and no answer are down. A new HTTP companion in `conf` is covered automatically.
- The resource completes only once healthy (`wait = true`, `wait_timeout = 180`), and `images` depends on `load`, because the pushes ride this LB.
- Debug: `docker inspect cloud-test --format '{{json .State.Health}}'` prints `unhealthy: <ip:port>` for a failing target.
