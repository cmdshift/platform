# nodes

The Talos-in-Docker cluster: ctrl + work node containers, machine secrets and config, bootstrap, and kubeconfig/talosconfig. Sections: `## nodes` (containers, rebuild), `## machine config` (templates, decoder, OIDC), `## kubeconfig` (outputs, endpoint).

## nodes

### Traps

- **Machine config is first-boot-only.** `docker_container.ctrl`/`.work` boot Talos with the config base64'd into the `USERDATA` env, and `ignore_changes = [env]` keeps it. Any template change needs a full destroy/apply (the `cluster-rebuild` skill). There is no apply-to-running-nodes path: provisioning through the leastconn LB fails nondeterministically against maintenance-mode nodes, which present an unauthenticated self-signed apid cert (`certificate signed by unknown authority`).
- **A 10s timeout means a stale port binding.** `talos_machine_bootstrap` and `talos_cluster_kubeconfig` carry 10s create timeouts. The healthy path is sub-second, so a transport hang is the stale published-port trap ([cluster/local/README.md](../README.md) `## cluster/local`), not a slow boot.
- **Container mode has no `talosctl reboot`.** `docker restart <ctrl-container>` is the convergence path for a wedged node.
- **Node-fs writes go through `docker cp`, and `docker cp` preserves source ownership.** The node containers carry no shell or coreutils (`docker exec <node> ls` → `executable file not found`), so node-fs access is `docker cp` in/out — there is no other sanctioned surface. A `docker cp` from the macOS host lands the file with the source's uid/gid (501:20 on Docker Desktop); a caps-dropped root workload then fails on it (the collector agent — uid 0, all caps dropped but `DAC_READ_SEARCH`, which bypasses read, not write — crashlooped on bbolt's O_RDWR open: `storage client: … permission denied`). Write root-owned bytes via a stdin tar: `tar --uid 0 --gid 0 -cf - <file> | docker cp - <node>:<path>`.

### Facts

- **Endpoint**: `https://cmd.local.test:6443`, baked into the cert SANs. It resolves to the `load` LB (`10.0.64.1`), which terminates apiserver (`:6443`) and apid (`:50000`) TCP with leastconn over the ctrl backends. `var.cmd` holds only those coordinates (hostname + private IP from `conf`); there is no cmd container. Nodes publish no ports, so talosctl reaches every node's apid through the LB.
- **Topology**: one ctrl node (single etcd, a deliberate testbed choice; `ctrl_nodes` must be odd) and two workers. Each node attaches to the ipvlan network (static IP) and the bridge (egress).
- **Files**: `main.tf` (containers, bootstrap, kubeconfig), `data.tf` (the `talos` image pin, `talos_client_configuration`, and the per-role `talos_machine_configuration` patch lists), `locals.tf` (rendered patches), `variables.tf` (`cluster` name + versions, `net`, `dns`, `cmd`, `ctrl`/`work` node maps, `registry` hostname, `oidc_issuer_url` from `auth`), `outputs.tf`.

### Sizing

- ctrl 6Gi, work 8Gi each (observed peaks: ctrl ≤4.1Gi, work ≤3.0Gi; the work headroom covers the observability stack).

## machine config

### Traps

- **The strict machine-config decoder drops nodes silently.** One unknown field in a template (an audit-policy field did it) takes down the kube-apiserver static pod with no container logs. Validate every new field against the running Talos version's machine-config schema before it lands. When diagnosing, preview the rendered config: `terraform state pull` → `data.talos_machine_configuration.ctrl.machine_configuration` → `yaml.safe_load_all` (multi-doc: each patch appends a document). Fingerprints: [runbooks/local/cluster-rebuild.md](../../../runbooks/local/cluster-rebuild.md).
- **The OIDC CA needs `cluster.apiServer.extraVolumes`.** The apiserver static pod renders a fixed hostPath set; without the hostPath mount (Talos field names `hostPath`/`mountPath`/`readonly`) it can't see `/var/etc/oidc/ca.crt` and crash-loops at OIDC init with no logs.
- **`oidc-issuer-url`'s trailing slash is load-bearing**: the apiserver exact-matches the discovery doc's `iss`.
- **The registry mirror is strict** (`skipFallback: true`): an image from a registry outside the angos `registry_map` hard-fails at pull.

### Facts

- **Patch lists**: ctrl gets `cluster` + `base` + `ctrl` + registry mirror + user volume; workers get `base` + `work` + registry mirror + user volume.
- `templates/base.tftpl.yaml`: nameservers, cert SANs, node labels, kubelet flags, `forwardKubeDNSToHost`.
- `templates/cluster.tftpl.yaml` (ctrl only): control-plane endpoint, apiserver cert SANs, OIDC flags, the OIDC CA `extraVolumes`, the audit policy, CNI none (cilium installs later), kube-proxy disabled.
- `templates/ctrl.tftpl.yaml`: the OIDC CA file and the Talos API access roles/namespaces for pods (etcd backups). Image pulls aren't gated by that namespace list. Workers never validate `auth.cloud.test`, so `base` doesn't carry the CA.
- `templates/work.tftpl.yaml`: a stub.
- `templates/registry-mirror-config.tftpl.yaml`: a wildcard containerd mirror sending every registry to the angos cache with the original path preserved; containerd appends the upstream host as `?ns=`. A new upstream needs only a `registry_map` entry in the registry module.
- `files/user-volume-config.yaml`: the `local-path-provisioner` UserVolumeConfig (system disk, max 128GB), on every node.
- **Audit policy**: `files/audit-policy.yaml`, loaded verbatim into the ctrl `cluster` patch; the worker patch list doesn't carry it. It is the reviewed policy beyond Talos's bare Metadata default (kube-bench CIS 3.2.2 WARNs that default), written so the Talos 1.14 migration moves it verbatim into `KubeAuditPolicyConfig.configuration`.
- **Platform root CA**: read from `.temp/tls/root_ca.crt` and planted at `/var/etc/oidc/ca.crt` for the apiserver's OIDC client.

## kubeconfig

### Traps

- **The kubeconfig/talosconfig embed the cmd hostname verbatim.** `talos_cluster_kubeconfig.endpoint` is only the fetch path; the server URL comes from `cluster.controlPlane.endpoint` (`https://cmd.local.test:6443`). The outputs are raw: `kubeconfig = kubeconfig_raw`, `k8s_client_config` raw, and `talosconfig` with only a cmd-IP→hostname replace. The host resolves `cmd.local.test` through dnsmasq, so kubectl and the bootstrap providers need nothing else.
- **In-cluster consumers use `kubernetes.default.svc:443`**, a standard apiserver SAN, never the host loopback. `tools/bin/bench` rewrites the server that way when it stages its kubeconfig Secret.

### Facts

- `outputs.tf`: `kubeconfig`, `kubeconfig_oidc` (kubelogin exec-plugin twin rendered from `templates/kubeconfig-oidc.tftpl.yaml`: issuer from `var.oidc_issuer_url`, client `kubernetes`; RBAC maps the `groups` claim through the `access/` group bindings), `k8s_client_config` (the bootstrap root's readiness gate), `talosconfig`, `boot_node`, `ctrl`, `work`, `public_endpoint`.
- The root module writes them to `cluster/local/.temp/` (`kubeconfig`, `kubeconfig-oidc`, `talosconfig`); `.envrc` points `KUBECONFIG` and `TALOSCONFIG` there.
