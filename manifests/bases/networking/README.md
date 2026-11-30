# networking

Cilium: the CNI, the Gateway API controller, wireguard encryption, and hubble. The network policy objects live in [networking-config](../networking-config/README.md); the cloud deltas in [clusters/cloud/notes.md](../../clusters/cloud/notes.md).

## networking

### Facts

- **Flux-adopted**: the live release is the HelmRelease `kube-system/cilium`, adopted in place over the terraform bootstrap release. Value changes are edits to `clusters/local/networking/cilium-values.yaml` + `helm_wait`, never rebuilds.
- **dependsOn**: `crds`, `certificates`, `certificates-config`, `security-config`. The issuers are Ready before the gateway listeners in `networking-config` request certificates.
- **Connectivity test**: `cilium_test` runs the full test with temporary admission scaffolding (the `cilium-test` skill; manual procedure in [runbooks/local/cilium-connectivity-test.md](../../../runbooks/local/cilium-connectivity-test.md)).
- **`*.cloud.test` from the host** resolves through dockerd's native port publishing. If host curls to companions time out while cluster traffic works, the binding is stale: restart `cloud-test` (the `cluster-rebuild` runbook).

## cilium

### Traps

- **Pin in lockstep**: the chart version is pinned twice, `cilium_chart_version` in `cluster/local/bootstrap/variables.tf` and `version` in `cilium.helm-release.yaml`. Flux adoption converges the live release to the HelmRelease pin, so pins that drift apart silently change the version on the first reconcile after a rebuild. Move both together.
- **1.20.2 is the kernel floor**: older 1.20.x agents crash at startup on the host's kernel 7.2 (`FnSetRetval` verifier rejection, cilium/cilium#48016). 1.20.2 ships the fix (`b73ca6e8`, `bpf_core_enum_value_exists()` for HAVE_SET_RETVAL). Never pin below it.
- **Values-only upgrades don't restart cilium-operator**: helm updates the `cilium-config` ConfigMap and rolls the agent DaemonSet (`rollOutCiliumPods`), but the operator's pod template is unchanged, so it keeps its old startup flags (the GatewayClass stayed unclaimed on a stale `--kube-proxy-replacement='false'`). After any values change that gates an operator flag, run `kubectl -n kube-system rollout restart deploy/cilium-operator`.
- **The metrics Services need `metricsService: true`**: the chart otherwise renders the headless `cilium-agent`/`cilium-operator` Services only inside the ServiceMonitor block, and no ServiceMonitor is enabled. Dropping `prometheus.metricsService` or `operator.prometheus.metricsService` deletes the Service, and the collector finds 0 targets while the pods stay healthy.
- **KPR before kube-proxy removal**: never remove kube-proxy before `kubeProxyReplacement: true` is live. The ClusterIP DNAT gap makes coredns unreachable and flux reconciles nothing. Talos `proxy.disabled: true` stops rendering kube-proxy but never deletes an applied DaemonSet (the ManifestApplyController never prunes); a leftover one needs a one-time `kubectl -n kube-system delete ds kube-proxy`.
- **`hubble.ui.httpRoute.enabled: false` stays explicit**: the chart nil-pointers when the key is absent.
- **A chart DaemonSet stuck `InProgress`** under helm remediation usually waits on an in-cluster service that isn't up yet. Find that dependency before retrying the upgrade.
- **`Degraded(1)` on the agent health module is cosmetic**: it probes `/var/run/cilium/health.sock`, which doesn't exist because chart `health.enabled` defaults false.
- **No agent log-format flag** (checked via `--help`): agent logs stay logfmt.

## cilium values

### Facts

- **`kubeProxyReplacement: true`** + Talos `proxy.disabled: true` (`cluster/local/nodes/templates/cluster.tftpl.yaml`): KPR is the Gateway API controller prerequisite; without it the operator refuses the GatewayClass (`Gateway API support requires kube-proxy-replacement enabled`). Nothing else used kube-proxy DNAT (no NodePort services). Check: `cilium-dbg status` → `KubeProxyReplacement: True [Direct Routing]`. Masquerading stays IPTables (`bpf.masquerade` off).
- **`encryption.type: wireguard`**: the cloud encryption decision (cloud notes) applies locally too.
- **`upgradeCompatibility: null`**: chart convention; set it to the previous version only when an upgrade needs compatibility mode.
- **Metrics**: `prometheus.enabled` (agent :9962, off by chart default) and `hubble.relay.prometheus.enabled` (relay :9966); the metrics collector scrapes both metrics Services.
- **Local-only values** (cloud deltas in the cloud notes): `k8sServiceHost: localhost` / `k8sServicePort: 7445` (KubePrism, ports as-is on Talos), the node-local API endpoint cilium needs before pod networking and in-cluster DNS exist; `cgroup.autoMount.enabled: false` + `hostRoot` (the nodes are containers); `gatewayAPI.hostNetwork` on `k8s-role/work` nodes (publishes the LB ports on the docker host); `l2announcements` (the docker bridge is one L2 segment).
- **Portable as-is**: `ipam.mode: kubernetes`; validate it under real traffic in the cloud.

## cilium sizing

### Sizing

- **Agent**: requests 100m/512Mi, limits 1000m/768Mi. CPU: 12h P99 85m with 7.5% of CFS periods throttled at a 50m request (eBPF and encryption bursts); 21.8% throttled at a 200m limit. Memory: agents run 296-351Mi, the busiest node 368Mi steady with the auth-proxy Gateway L7 routes. 512Mi ≈ 1.4× that node and the limit is 1.5×; a 672Mi limit OOM-killed it (`pod_oom_killed` mails via mailpit).
- **Envoy**: 64Mi request; steady ~25Mi, connectivity-test L7 traffic pushed a busy node to ~69Mi.
- **Operator**: 200m CPU limit (7.3% of CFS periods throttled at 40m).
- **hubble-ui**: backend/frontend CPU limits 400m/100m (at 100m/20m they throttled 13.6%/33%; at 200m the backend still throttled 6.7% over a post-rebuild window — startup-ramp bursts, steady state 1.4% with P99 1.2m — and rebuilds recur every few days, so the limit doubled instead of waiting out a 7d window). Requests stay lean 10m.
