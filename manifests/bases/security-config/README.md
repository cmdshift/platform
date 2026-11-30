# security-config

TracingPolicies, the namespace ResourceQuota, and the VPAs for the [security](../security/README.md) group. Policy mechanics (podSelector, CRD shapes, probe and collateral check, kill-event visibility, kernel checks) are in the security README; this file holds each policy's scope and rationale.

## security-config

### Traps

- **Unregistered TracingPolicy files never deploy**: `kustomization.yaml` lists every resource explicitly, and an unlisted policy silently never reaches the cluster. `kustomization_audit` FAILs it.
- **A policy retires by deleting its file** (`prune: true`); there is no health gate (TracingPolicies are conditionless). Kustomization knobs: [security README](../security/README.md) `## security`.

### Facts

- **Ordering**: dependsOn `security` (the TracingPolicy CRDs are operator-managed, so CRs reconcile after the operator) and `autoscaling` (VPA CRDs).
- **Modes**: `exec-inventory`, `privileges-raise`, and `bpf-activity` only observe (Post actions or none, no `policy-mode` option); `kernel-modules`, `sensitive-host-paths`, and the 13 `exec-deny-list-*` policies carry `policy-mode: enforce`.
- **Alerts**: `tetragon_enforcement_kill` covers `kernel-modules|exec-deny-list-.*|sensitive-host-paths`; `tetragon_tracingpolicy_load_failed` covers load errors; `bpf_activity` (O2 SQL detector on `k8s_logs`) covers `bpf-activity` events outside kube-system/security ([observability-config README](../observability-config/README.md)).

## quotas

### Facts

- **`ResourceQuota/compute`** (namespace `security`, tetragon only): requests 1 CPU / 11Gi, limits 12 CPU / 14Gi, 20 pods.

### Sizing

- Request sum 1798Mi (agent 576Mi × 3 nodes + export-stdout 16Mi × 3 + operator 22Mi); limits sum 2817Mi (864Mi × 3 + 64Mi × 3 + 33Mi). Live quota `used` matches.
- limits.cpu 12 sits above the daemons' sum (agent + export-stdout 1100m × 3 + operator 500m = 3800m) so one rollout overlap fits (surge 4300m of 12000m). 11Gi/14Gi memory holds wide.

## vertical-pod-autoscalers

### Facts

- `tetragon` and `tetragon-operator`, both `updateMode: "Off"` (recommendations only). Policy: [autoscaling README](../autoscaling/README.md).

## exec-inventory

### Facts

- **Unfiltered `security_bprm_check` monitor over all pods** (`podSelector: matchLabels: {}`): no binary filter, no rateLimit, no `spec.options` (monitor is the CRD default).
- **It is the evidence base for deny-list widening**: legit binaries become the allowlist by absence. A deny-class binary (the `deny-shell-entrypoint` list) that never appears in a namespace's stream is safe to kill there. Review the namespace with `exec_inventory [duration]` before widening; the stream undercounts entrypoint execs ([security README](../security/README.md) `## tetragon events`).

## kernel-modules

### Facts

- **Enforce**: Override(EACCES) on `security_kernel_module_request`, because every Go runtime's first `socket()` probes missing modules and a Sigkill would kill arbitrary controllers. Sigkill on real loads (`do_init_module`, `security_kernel_read_file` with READING_MODULE). Talos denies `CAP_SYS_MODULE` to containers, so the Sigkill path is armed but unreachable from pods.
- Burn-in before the flip: 327 events in ~6h, all benign. The Override attach needs the agent's `disable-kprobe-multi` ([security README](../security/README.md) `## tetragon kernel`).

## sensitive-host-paths

### Traps

- **The probe ritual does not apply**: a probe pod can't open these paths without already being malicious. Verify at load (enforce mode on every agent, NENFORCE baseline 0) plus the collateral check (no 137s, no `tetragon_enforcement_kill` over the watch).

### Facts

- **Enforce, Override(EACCES), not Sigkill** (a kill would take interpreters down mid-open), pod-ns filtered, on `/var/lib/etcd` (Prefix) and `/run/containerd/containerd.sock` (Equal).
- **Defense-in-depth, not a live-kill guarantee**: the 7-day monitor burn-in was structurally empty (zero kprobe events, per-agent NPOST=0, no metric series) because only host-ns processes (etcd, kubelet, containerd) touch the paths.
- **Widening** the path list (velero file-system backup, local-path, bpf paths) needs a carve-out analysis first.

## privileges-raise

### Facts

- **Monitor**: pod-side privilege-escalation attempts (setuid/setgid/capset/userns), adapted from the tetragon policylibrary. Needs `enableProcessCred` in the agent values. It is the case that proved the policy-level podSelector requirement: the per-hook `Pid NotIn host_ns` filter let runc through live.

## bpf-activity

### Traps

- **Arg types must match the BTF-declared type** or every agent load logs a pre-validation warning; the CRD enum spells the unsigned-long type `ulong`, not `unsigned long` (`cr_validate` catches it).

### Facts

- **Pod-filtered** (`podSelector: matchLabels: {}`, the exec-inventory shape) so its events reach O2 with pod attribution; expected actors are cilium (kube-system, exporter-dropped) and tetragon (security ns, excluded from the detector). Measured steady-state O2 volume: 0 events over the first hour after the pod filter landed (gRPC-side saw only the ~185-event reload burst), so the conditional `NotIn [tetragon]` selector stays unapplied. End-to-end export proven live: a shell-free probe pod in `storage` (GNU `find`+`head` on a bpffs pin — no shell, so deny-shell-entrypoint scope doesn't bite; throwaway PolicyException, deleted after) fired `security_file_permission` MAY_READ on `/sys/fs/bpf` and landed pod-attributed in O2, which fired `bpf_activity`. Note the exporter can lag a freshly registered FILTERID by tens of minutes (probes at +65/+77 min post-reload did not export, +82 min did) — don't call a new filter dead until the exporter has had time.
- **Monitor**: BPF program loads, perf_event, bpffs, map creation; expected actors are cilium and tetragon only. `security_bpf_map_alloc` (before Linux 6.9) and `security_bpf_map_create` (6.9+) both carry `ignore.callNotFound`, since one is always missing. `bpf_activity` (O2 SQL detector on `k8s_logs`) covers its events outside kube-system/security ([observability-config README](../observability-config/README.md)).

## exec-deny-list

### Traps

- **Lockstep with admission**: the binary list (shells, interpreters, net/exec tools, `/bin/busybox` + `/usr/bin/busybox`) is verbatim `deny-shell-entrypoint`'s. Change both in the same edit ([policies README](../policies/README.md)).
- **A new workload in a deny-listed namespace is out of scope until its label joins the selector values** (flux controllers by `app`, the rest by release instance label). Check the scope table when adding a release.
- **strimzi-kafka-operator is deliberately absent** from `exec-deny-list-datastores`: its entrypoint execs `env → bash → script` with no values knob, so enforcement would kill every startup, and a selector can't exempt one binary. The admission layer and exec-inventory carry its coverage; strimzi-managed pods (entity operator, brokers) are out of scope the same way.
- **Accepted collateral, storage**: local-path helper pods exec `/bin/sh /script/setup` and inherit the provisioner's instance label, so this policy kills a helper's shell exec; admission is covered by `allow-local-path-helper-pod` ([storage README](../storage/README.md)). Unscoped execs (debug shells) are still killed.
- **Out of scope, scanning**: trivy scan Jobs exec `/bin/sh -c` legitimately and carry only `managed-by=trivy-operator`; `allow-trivy-scan-jobs` is their admission exception.

### Facts

- **Enforce, Sigkill on `security_bprm_check`**, one policy per namespace or disjoint label group. `kube-system` is excluded (host-ns static pods).
- **flux-system, policies, secrets went straight to enforce on static evidence**: every container runs its image entrypoint directly, there are no CronJobs, and the bootstrap "hooks" are annotations, not Jobs, so nothing legit execs a shell at steady state or rebuild.

## exec-deny-list scopes

### Facts

| policy | pods in scope | selector |
|---|---|---|
| `exec-deny-list-flux-system` | helm/kustomize/notification/source controllers | `app` In (add future controllers) |
| `exec-deny-list-policies` | kyverno | instance `kyverno` |
| `exec-deny-list-secrets` | external-secrets | instance `external-secrets` |
| `exec-deny-list-access` | hubble-auth-proxy + openobserve-auth-proxy | instance In `hubble-auth-proxy`, `openobserve-auth-proxy` |
| `exec-deny-list-certificates` | cert-manager | instance `cert-manager` |
| `exec-deny-list-datastores` | cnpg and valkey operators | instance In `cloudnative-pg`, `valkey-operator` |
| `exec-deny-list-security` | tetragon agent + operator | instance In `tetragon`, `tetragon-operator` |
| `exec-deny-list-observability` | openobserve, the collectors | instance In `openobserve`, `openobserve-collector` |
| `exec-deny-list-backups` | velero controller + node-agent | instance `velero` |
| `exec-deny-list-backups-jobs` | kopia repo-maintenance Jobs | `velero.io/repo-name` Exists (velero-generated, no instance label) |
| `exec-deny-list-backups-talos` | talos-backup CronJob | name `talos-backup` |
| `exec-deny-list-scanning` | trivy-operator, trivy-server | instance In `trivy-operator`, `trivy-server` |
| `exec-deny-list-storage` | local-path-provisioner + its helper pods | instance `local-path-provisioner` |

- The three backups policies are separate because selector terms AND: no pod carries velero, kopia-job, and talos-backup labels at once.
