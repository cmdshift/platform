# security

Tetragon (runtime enforcement, eBPF) plus [security-config](../security-config/README.md) (TracingPolicies, quota, VPAs). Static scanning is the [scanning](../scanning/README.md) group; kube-bench runs are episodic scaffolding (`## kube-bench`).

## security

### Traps

- **Pods that start before the agents load are invisible to every pod-scoped TracingPolicy** until their container restarts: the BPF policy filter learns pods at container start and nothing backfills (`enable-cri` is the chart default `false`). A pod restart or rollout re-arms it.
- **`security-config` health gates the whole tree**: a schema-invalid TracingPolicy freezes every reconcile below it (`cr_validate`/`dryrun_check` catch it first); running workloads are unaffected.
- **A `security` reconcile flips every Kustomization to `dependency … is not ready` briefly.** The cascade settles within a `flux_wait 15` cap; a `flux_wait -c` snapshot mid-cascade is not a wedge.
- **Outside the gate**: what terraform bootstraps before flux (cilium; the flux controllers, which the `flux` group's HelmRelease adoption re-rolls after `security-config`, so every flux-system pod post-dates the policies), the tetragon pods themselves, and the seconds between `security-config` applying and the agents loading it (TracingPolicies are conditionless).
- **Post-rebuild probe is mandatory**: `tetragon_probe exec-deny-list-flux-system` → exit 137 before trusting the ladder. On 0, roll-restart the deny-list workloads (flux controllers one at a time).
- **The probe proves the policy, not existing-pod visibility** (it schedules a fresh pod). Visibility check: run `tetra getevents -o json --policy-names exec-inventory` on the pod's node while exec'ing in the pod and look for the exec's `linux_binprm_arg.path`. Never filter with `--pods`: bprm_check events are pod-less and the filter drops them all.

### Facts

- **First workload wave**: `security` dependsOn only `namespaces`/`sources`/`crds` (tetragon has no PVCs), with `wait: true`. Every group that renders a pod-creating kind lists `security-config` in its `dependsOn`, so agents and policies (exec-inventory included) are live before any workload pod starts.
- **The autoscaling exception**: `security-config` renders VPAs, so it dependsOn `autoscaling` as well as `security`, and the vpa recommender dependsOn `security` (pod-filter visible, ahead of the policies). `dependency_audit` FAILs a pod-running group missing its edge ([autoscaling README](../autoscaling/README.md)).
- **`security-config` Kustomization knobs**: `prune: true` on purpose (a TracingPolicy retires by deleting its file); no `wait: true`, because TracingPolicies are conditionless (the wait trap: [flux README](../flux/README.md)).

## tetragon

### Traps

- **Tracefs in Talos-in-Docker container mode**: machined skips the pseudo-fs submounts, so `/sys/kernel/tracing` is an unmounted sysfs dir. The agent's auto-mount refuses to mount over the kubelet's hostPath bind ("instance exists with other type") and kprobe attach dies ("neither debugfs nor tracefs are mounted"). A HelmRelease `postRenderers` patch adds the privileged `busybox:1.37` init container `mount-tracefs`, which mounts tracefs only when `stat -f -c %t /sys/kernel/tracing` isn't `74726163`, with `mountPropagation: Bidirectional` on its mount and the agent's. Real Talos mounts tracefs, so the guard makes it a no-op there ([cloud notes](../../clusters/cloud/notes.md)).
- **Admission on a fresh bootstrap**: `allow-tetragon-security-contexts` lives in `policies-config/`, which lands after this group. If kyverno's webhook arrives mid-install, flux's 5s retry admits the agents once the exception lands; it applies before a background scan flags anything.
- **The loaded signal is `tetra tracingpolicy list`** plus the `tetragon_tracingpolicy_load_failed` alert, never Kustomization health.
- **tetra access**: gRPC binds node loopback (`tetragon.grpc.address: localhost:54321`). Run `kubectl -n security port-forward ds/tetragon 54321:54321`, then `tetra --server-address localhost:54321 …`. The subcommand is `getevents` (no `events`); filter with `--policy-names`.

### Facts

- **Release**: `tetragon.helm-release.yaml` from the `cilium` HelmRepository. TracingPolicy CRDs are operator-managed (`crds.installMethod: operator`): tiny release, no hook jobs, no 1MB-secret risk.
- **Posture**: PSS `privileged` namespace. The agent runs privileged with hostPaths `/proc`, `/sys/fs/bpf`, `/sys/kernel/tracing` (Talos ≥1.12 tracefs); its CNP is in `networking-config/`.
- **Values** (`clusters/local/security/tetragon-values.yaml`): `hostNetwork: true` is load-bearing (process visibility needs the host netns). `enableProcessCred` feeds privileges-raise. `disable-kprobe-multi` is the kernel workaround (`## tetragon kernel`). Agent metrics `:2112` and operator `:2113` are scraped by the metrics collector. The `export-stdout` container streams events to stdout → collector → OpenObserve.

### Sizing

- **Agent** request 576Mi / limit 864Mi: 7d P99 296–414Mi × 1.2, VPA target 561Mi, 7d max 509Mi; limit 1.5×. Memory is a warmup ramp then a GC sawtooth, not a leak (the data cache is capacity-bounded). CPU 25m / 1000m.
- **Operator** 22Mi / 33Mi (fresh VPA target 22Mi, limit 1.5×); near-idle. **export-stdout** 10m/16Mi · 100m/64Mi; near-idle at burn-in.

## tetragon kernel

### Traps

- **The kernel is the docker host's**: the Linux host kernel, or the OrbStack/Docker Desktop VM kernel on macOS (`kubectl get nodes -o wide`, KERNEL-VERSION). Check it before adopting any eBPF or fanotify tool; the cost of skipping is a startup-dead DaemonSet on every node. Cilium's kernel findings: [networking README](../networking/README.md).
- **Node-targeted talosctl needs `-n <node-ip>`**: the talosconfig context sets no default node (`talosctl config get-contexts`; IPs from `kubectl get nodes -o wide`).
- **fanotify permission events need `CONFIG_FANOTIFY_ACCESS_PERMISSIONS=y`**: a fanotify container watcher's init is unconditional, so without it the tool dies at startup on every node; there is no partial enable.
- **`CONFIG_BPF_LSM=y` is not proof of LSM-hook support**: when the BTF lacks the `bpf_lsm_*` hook, `lsmhooks:` policies fail to load ("lsm hook security_file_open not found in BTF"). Ritual: `talosctl -n <node> read /proc/kallsyms | grep -wE "[Tt] (<symbols>)"` before writing the policy, then `cr_validate` before `sync_wait`. Plain kprobes on the same symbols work and `fmodret: true` is supported, so Override stays available. Inlined symbols (`free_module`) don't attach; local `t` symbols (`do_init_module`) do.
- **Kernel 7.2 rejects kprobe_multi attach for Override actions** on `security_kernel_module_request`, so the agent runs `extraArgs.disable-kprobe-multi: "true"` (upstream hint `--disable-kprobe-multi`). It is a host-kernel workaround: re-verify on any other kernel.
- **Each eBPF instrumenter is on its own**: probes that load cleanly for tetragon are not evidence for a different instrumenter's probe set (cilium's kernel pin and a removed auto-instrumentation tracer's host-kernel panic are the two data points). Verify every probe set against this kernel before adoption.
- **A probe that panics the HOST, not just its pods, is a destroy-and-rebuild event** (container mode has no `talosctl reboot`), and a clean deploy window is not stability — probe paths fire on workload mix, so treat the first 24-48h of any new eBPF workload as burn-in. Adoption landmines for any future instrumenter: chart defaults can force hostNetwork (context propagation) and in-namespace tracefs hostPath mounts; both need PolicyExceptions.

### Facts

- **eBPF prerequisites are present**: `CONFIG_DEBUG_INFO_BTF=y` (+ `/sys/kernel/btf/vmlinux`), `KPROBES`/`KPROBE_EVENTS`, `FTRACE_SYSCALLS`, `TRACEPOINTS`. Verify with `talosctl -n <node> read /proc/config.gz | zcat | grep BTF` (no extra container).

## tetragon policies

### Traps

- **Every policy carries a policy-level `podSelector`**: the per-hook `matchNamespaces Pid NotIn host_ns` filter did not exclude host processes live (runc's setuid calls kept firing); the podSelector does (sensors show a non-zero FILTERID). Policies without one never reach the export sink while `enable-policy-filter: true` (tetra gRPC sees everything). The selector is also the enforcement scope.
- **LabelSelector terms AND**: one `matchExpressions` with several keys can't mean "A or B"; it matches nothing, silently. Pods with disjoint label sets get sibling policies sharing the name prefix (`exec-deny-list-backups` / `-backups-jobs` / `-backups-talos`); the `exec-deny-list-.*` alert regex covers any suffix.
- **`tetragon_probe --all-values` probes every `In`-selector value** (a widened selector's new value is the thing to prove); the default probes the first. It can't express `Exists` (`exec-deny-list-backups-jobs`) — an Exists-only selector yields no probe label, out of scope by construction; scope-check before trusting a 0. The output prints the policy's FILTERID: 0 = no filter armed, events never reach the export sink.
- **CRD 1.7.1 shapes**: no `Kube` namespace matcher (scope by `podSelector`, one policy per namespace or disjoint label group); the Override error field is `argError` (`errno` fails `cr_validate` with `unknown field`); `spec.options` is a list of `{name, value}`, and `policy-mode` takes `enforce`/`monitor` (`enforcement`/`monitor_only` load_error on every agent while flux apply succeeds).
- **Arg types must match the BTF type**: `type: file` on `security_bprm_check` passes `cr_validate`, logs a load-time "validation warning" ("type (struct linux_binprm *) does not match spec type (file)"), and never enforces; `linux_binprm` works. After loading any kprobe policy, grep agent logs for `validation warning` and confirm NENFORCE > 0 with a live probe.
- **A freshly registered FILTERID lags its export to O2 by tens of minutes**: events visible on raw gRPC (`tetra getevents`) immediately after a policy edit that arms a filter may not reach O2 for an hour+ — a zero-row O2 query inside that window proves nothing; check gRPC first, or wait past the lag before declaring the export path dead.

### Facts

- **Mode changes are manifest edits** (`spec.options`), never `tetra tp set-mode`: flux is the source of truth.
- **Collateral check** for any flip to enforce: enforce mode on every agent, `tetragon_probe <policy>` → 137, then, over the watch, no other 137 exits and per-node NENFORCE == probe count. That exonerates the policy from any restart wave in the same window. Per-policy scope and rationale: [security-config README](../security-config/README.md).

## tetragon exec-deny-list

### Traps

- **Container-init execs escape pod-scoped enforcement**: the pod context isn't resolved when a container's entrypoint execs, so a shell-entrypoint container starts unharmed; post-init execs (`kubectl exec`, controller children) are killed. The admission-time backstop is `deny-shell-entrypoint`, whose binary list must move in lockstep with the deny-lists ([policies README](../policies/README.md)). Image threats are trivy's and kyverno's surface.
- **`linux_binprm` matches the resolved path** (symlinks followed), so lists name the real binary. Alpine/busybox-symlink images resolve every applet (`sh`, `wget`, `nc`) to `/bin/busybox`, hence `/bin/busybox` + `/usr/bin/busybox` on every list; that kills every applet in scope, which the scope audit accepted (in-scope busybox images: flux, trivy-operator, trivy-server, the tetragon agent; none execs post-init). Hardlinked busybox (the official `busybox` image: local-path helper, `mount-tracefs`, the probe) keeps the requested name. Usrmerged distros resolve `/bin/sh` → `/usr/bin/dash`, already listed; `Prefix` covers versioned targets (`/usr/bin/python3.12`).
- **Not covered: `/usr/local/bin/*` interpreters** (official python/node/ruby images). No in-scope image carries them; add them before one lands.
- **The probe can't surface a symlink gap**: its busybox hardlinks every applet. Spot-check a real `kubectl exec … /bin/sh` into a running pod of each new image family.
- **`kubectl exec` debug shells into in-scope running containers are killed** (verified on flux controllers and trivy pods: 137, NENFORCE == test kills). Diagnose through the observability stack or a temporary `policy-mode: monitor` manifest flip.

### Facts

- `deny-shell-entrypoint` sees pod CREATE/UPDATE only, never `kubectl exec`; runtime debug shells are this layer's. The two layers see different strings: admission the command as written, tetragon the resolved file.

## tetragon events

### Traps

- **`tetragon_kill_events_total` does not exist** in 1.7.1 or upstream. The `tetragon_enforcement_kill` alert reads `increase(tetragon_policy_events_total{policy=~'kernel-modules|exec-deny-list-.*|sensitive-host-paths'}[10m]) > 0`; the series materializes on the first enforcement event. On a chart bump past 1.7.1, move it to `tetragon_tracingpolicy_selector_actions_total{action=~"signal|override"}` (per-selector BPF counters, upstream commit `0b1125d2a`) and re-test whether the agent backfills pre-existing containers.
- **bprm_check enforcement events are pod-less**: the hook fires pre-exec, so the event is attributed to runc's fork record (`process.pod=nil`, namespace `""`). The exporter denylist (chart default `{"namespace":["", "cilium", "kube-system"]}`) drops them from O2, and `tetragon_policy_events_total` counts them with empty labels. Never remove `""` from the denylist: it would flood the log store with all host process activity.
- **Compact output renders them as `❓ syscall <node> /usr/bin/runc security_bprm_check`**, easy to misread as runc noise. Use `tetra getevents -o json` (`policy_name`, `action`, `args[0].linux_binprm_arg.path` = the denied binary); the killed exec also shows as `/bin/sh` exit 137.
- **A rebuild produces 3-5 runc fork kills** in the deny-list namespaces (`tetragon_policy_events_total{binary="/usr/bin/runc"}`). The alert has no sustained window, so they fire it once per rebuild; that is expected. `increase(…[24h])` reads 0 once the burst is over: the evidence is in `tetra getevents -o json`, not the metric history.

### Facts

- **exec-inventory events** are post-exec `process_exec` records with full pod attribution, streamed by `export-stdout` under the exporter's labels; no `policy_name` field (attribution is by event shape). ~0.4 events/min cluster-wide at steady state; agent tax 3-4m CPU, no memory shift. Standing watch: `exec_inventory [duration]`. The stream undercounts container-init execs, so an empty result never proves a binary never runs at container start (the kyverno backstop owns that half).

## api-audit-log

### Facts

- **Decision: the shipped copy is redacted, the node file is not.** The ctrl-node audit policy (`cluster/local/nodes/files/audit-policy.yaml`) logs secret mutations at RequestResponse, so the node-local file (root-only 0700/0600, rotated on the node) carries full secret `data` for review depth. The O2 `k8s_audit` copy is Metadata-equivalent: the agent collector's stanza `remove` operators strip `requestObject`/`responseObject`/`object` from secret events before export (`clusters/local/observability/openobserve-collector-agent-values.yaml`), so secret values never sit in rustfs parquet or the cookie-gated store. Verified with a thrown-away secret: user/verb/objectRef/status present, payload absent.
- **A change to the node policy's secret rules re-checks the collector redaction in the same change.**

## kube-bench

### Traps

- **The kubelet's rootfs is curated**: `/var/lib/etcd` is invisible to hostPath mounts even though machined sees it (`hostPath type check failed: is not a directory`). Node checks cover only paths the kubelet needs (`/etc/kubernetes`, `/var/lib/kubelet`).
- **Control-plane static pod manifests are served, not stored** (`staticPodURL`): `/etc/kubernetes/manifests/` is empty on disk. Remap: dump the apiserver/controller-manager/scheduler specs with `kubectl get pod -o yaml` into an emptyDir mounted at `/etc/kubernetes/manifests`. etcd stays uncovered (a machined service, not a pod).
- **Nested mounts need a writable parent**: a hostPath File inside a read-only hostPath Directory fails at runc; use an emptyDir parent with read-only hostPath children.
- **In-pod kubeconfig**: the admin kubeconfig's server `https://cmd.local.test:6443` would hit the pod loopback, so `bench` rewrites it to `kubernetes.default.svc:443` when staging the Secret; the temp CNP egress rule is the `kube-apiserver` entity.
- **Pin the benchmark**: kube-bench releases lag Kubernetes; on 1.36.4, `cis-1.12` is the closest released set.

### Facts

- **Episodic, never committed**: `bench` creates the scaffolding imperatively (namespace `bench-scan` with privileged PSS, scoped PolicyException, temp CNP; delete-namespace cleanup, the cilium_test pattern). Logs land in `.agents/temp/bench-*/`. The image ships sh + kubectl + busybox: one container, no initContainer.
- **Triage ledger** (zero true-positive FAILs; the rest is benchmark-vs-Talos layout):
  - 1.2.30 `--service-account-extend-token-expiration` unset; 1.3.7/1.4.2 scheduler and controller-manager `--bind-address=0.0.0.0`; 4.3.1 kube-proxy metrics on 0.0.0.0; 1.2.5 `--kubelet-certificate-authority` absent (Talos-managed trust path); 4.1.1 kubelet systemd service file (Talos runs no systemd).
  - 1.2.6/1.2.7/1.2.8 FAIL on the legacy authorization flag's absence; the `--authorization-config` file form carries `Node, RBAC`.
  - The 1.1.x perms/ownership FAILs are podspec-dump artifacts (dump-created files can't carry 600/root:root; the `*conf` credential paths don't exist on Talos).
- **Cloud**: most layout noise disappears on real nodes ([cloud notes](../../clusters/cloud/notes.md)).
