# Cloud cluster notes (self-managed Talos)

What a cloud cluster does differently from the local Talos-in-Docker cluster, one `## <component>` per local component, so `grep '^## <component>'` lands here from the group README. Local-only settings carry `# remove in the cloud` / `# true in the cloud` at the value and are explained in `manifests/bases/<group>/README.md`; the accepted hardening deviations are `## Hardening deviations` in [manifests/README.md](../../README.md).

## cloud

### Traps

- **Mirror the group layout and dependency order**: same groups, same channels, same `dependsOn` edges (`dependency_audit` checks them), including `autoscaling` as its own early group. Observability is one `observability` / `observability-config` pair, and operators install into the namespace named after their group. A deviation gets documented here.
- **Kernel-compat gate before any eBPF-probe workload**: an eBPF auto-instrumentation agent panicked the local host kernel (7.2), the same constraint class as the cilium pin. Verify kernel compatibility on the cloud nodes first; such a workload also needs privileged PSS and a PolicyException covering capabilities, host namespaces, host paths, privileged, run-as-non-root, and seccomp.

### Facts

- **Per-cluster scalars are `${VAR}` tokens**: the cloud declares its own values in `manifests/clusters/cloud/<group>.yaml` Kustomization CRs (`spec.postBuild.substitute`), with no base edits (`## ${VAR} tokens` in [manifests/README.md](../../README.md)). Substituted groups: `networking-config` (`S3_FQDN`, `SECRETS_FQDN`, `AUTH_FQDN`, `SMTP_FQDN`, `REGISTRY_FQDN`) and `backups` (`S3_ENDPOINT`, `AWS_REGION`, `CLUSTER_NAME`).
- **valuesFrom layout carries over**: configMapGenerator → `valuesFrom`, values in plain `<release>-values.yaml` per overlay dir, per-entry `disableNameSuffixHash` and the watch label (`## valuesFrom` in [manifests/README.md](../../README.md)). `HELM_VERIFY_ROOT=manifests/clusters/cloud helm_verify` renders the cloud overlays.
- **Quotas, VPAs, PolicyExceptions, and TracingPolicies are base-layer plain manifests** (no tokens, no valuesFrom, no overlay references), so the layering needs no cloud adjustment; their values do (`## quotas`, `## policies-config`).

## companions

### Facts

- **None of the `cluster/local/` companions exists in the cloud** (rustfs S3, the secrets server, the `load` haproxy, mailpit, the sync container, the caching registry, rauthy). Every consumer of their endpoints points at a cloud service instead.
- **Overlay literals to replace** (not tokens): Bucket `main` endpoint (`clusters/local/flux-config/main.bucket.yaml`); ClusterSecretStore `main` URL; BSL `default` `s3Url` and region; O2 `ZO_S3_SERVER_URL`, `ZO_SMTP_*` host and the `alerts@cloud.test` sender; the oauth2-proxy `oidc_issuer_url`; trivy-operator `dbRegistry`, `javaDbRegistry`, and the registry mirror map (`registry.cloud.test/<upstream>`).
- **Base literals**: the openobserve-sync Job image `registry.cloud.test/platform/openobserve-sync:default` and the email destination recipient `admin@cloud.test` (`bases/observability-config/openobserve-sync/`). The cloud overlay rewrites both (kustomize `images:` and a patch).
- **rustfs** → provider object storage over TLS. Nothing is hand-sized: the local rustfs container runs without a docker memory cap.
- **secrets server** → the cloud secret backend behind ClusterSecretStore `main` (`## secrets`).
- **`load` haproxy and its TLS** (`*.cloud.test` on :443, a wildcard leaf from the terraform-managed platform intermediate in `cluster/local/certs/`, root CA host-provisioned with `step`) → a real LB or Gateway-API ingress; nothing to port.
- **Plain :80**: local machine clients (flux bucket, ESO store, velero BSL, registry mirror) use :80 deliberately. Cloud endpoints are TLS, so every consumer needs the platform root CA in its trust store (a mounted secret, not a :80 dodge).
- **mailpit** → a real SMTP relay (`## openobserve`); **sync container** → the cloud's flux source (`## flux`); **caching registry** → direct pulls (`## registry`); **rauthy** → an in-cluster IdP (`## auth`).

## talos

### Traps

- **KPR before kube-proxy removal**: `kubeProxyReplacement: true` is live everywhere and pairs with Talos `proxy.disabled: true`. Talos stops rendering kube-proxy but never deletes an applied DaemonSet, so a cluster that booted with it needs a one-time `kubectl -n kube-system delete ds kube-proxy`, after KPR is live: the ClusterIP DNAT gap makes coredns unreachable and flux deadlocks.
- **Controller-manager/scheduler `bind-address: 0.0.0.0`** (`cluster/local/nodes/templates/cluster.tftpl.yaml`, so the collector scrapes 10257/10259 by node IP behind TLS + bearer token): on VMs with public IPs, restrict 10257/10259 to the internal CIDR with a firewall or security-group rule.
- **`allowedKubernetesNamespaces` gates Talos API access only** (SA-secret consumption), not image pulls: Talos 1.13 pull verification is `ImageVerificationConfig` signature rules.

### Facts

- **KubePrism ports as-is**: cilium's `k8sServiceHost: localhost` / `k8sServicePort: 7445` is Talos KubePrism, the node-local API load balancer that Talos enables by default on port 7445 (the local templates don't set it; the rendered machine config carries `features.kubePrism: {enabled: true, port: 7445}`). Cilium needs it before pod networking exists. On cloud Talos keep it; re-decide only if KubePrism is disabled there.
- **Ctrl patches**: `kubernetesTalosAPIAccess.allowedRoles: [os:etcd:backup]` and `allowedKubernetesNamespaces: [backups]` (`## talos-backup`); the OIDC apiserver flags (`## auth`); the audit policy (`## api-audit-log`).

## bootstrap

### Facts

- **Readiness gate**: replicate the local bootstrap's `data "http"` poll of the kube API endpoint (CA-pinned, `cluster/local/bootstrap/data.tf`), gating the first kubernetes/helm resources so apply blocks until the API serves instead of needing a wait-and-re-run after node provisioning.
- **Cilium pin in lockstep**: a terraform-installed cilium is pinned twice (bootstrap variable + HelmRelease `version`); flux adoption converges to the HelmRelease pin, so move both together (`## cilium`).

## auth

### Facts

- **Local-only**: the rauthy companion (`cluster/local/auth/`, `auth.cloud.test`), the machine-config OIDC patches (`cluster.apiServer.extraArgs` OIDC flags, the planted `/var/etc/oidc/ca.crt` + `extraVolumes` in the ctrl patch), and the `.temp/kubeconfig-oidc` kubelogin kubeconfig all ride the docker topology. No manifest marker applies: the companion is terraform/docker, not flux-managed.
- **The cloud runs its IdP in-cluster** (a real deployment, not a companion); point the apiserver OIDC flags at that issuer's URL and CA instead of porting the local patch set.
- **RBAC carries over unchanged**: the `access/` bindings on the OIDC `groups` claim (`platform-admin` → `cluster-admin`, `platform-view` → `view` in `default`); only the issuer behind the claim differs.

## registry

### Facts

- **Cloud nodes pull direct from upstreams**: no angos companion, no wildcard containerd mirror (`RegistryMirrorConfig` `*` with `skipFallback: true`), so the local hard-fail for registries outside the angos map doesn't apply, and `registry_map` is unused. Mechanics: [cluster/local/registry/README.md](../../../cluster/local/registry/README.md) and [cluster/local/nodes/README.md](../../../cluster/local/nodes/README.md) `## machine config`.
- **Redirect-façade hosts**: `o2cr.ai` is a 302 façade to `public.ecr.aws/zinclabs/openobserve`. Cloud pulls follow the redirect, but keep the real home anyway (one less hop, identical manifests on both clusters).
- **Locally built images need a real registry** (ECR, GHCR): `platform/openobserve-sync` is built and pushed to angos by `cluster/local/images/`, and the cloud has no angos.
- **kyverno `global.image.registry: ghcr.io`** works the same without the cache; ghcr is the real upstream behind reg.kyverno.io.

## flux

### Facts

- **Keep the tight polling**: Bucket 1m, kustomization drift-heal 10m. The local tree loosens them to 5m/1h for interactive determinism (single operator, manual `sync_wait` + `flux_wait`); with multiple operators, frequent drift-heal is the enforcement of everything-in-files.
- **Source**: the local sync-container → rustfs Bucket path is companion plumbing; the cloud picks its own flux source and keeps the single-writer rule for it.

## secrets

### Traps

- **ExternalSecrets seeding a Secret that a controller owner-refs first** (CR-managed S3 IAM credentials, for example) use `target.creationPolicy: Merge`, not Create.

### Facts

- **ClusterSecretStore `main`** is the ESO webhook provider against the local secrets server (`http://secrets.cloud.test:80/<key>`); the webhook shape, the `:80` requirement, and the URL-encoded-key template are local. The cloud store points at its own backend; keep the `conditions` namespace list and the `<namespace>/<key>` path convention ([secrets-config](../../bases/secrets-config/README.md) `## main`).
- **Payloads to port**: `observability/openobserve-credentials` carries the derived `O2_AUTH_BASIC` (`## openobserve`); `backups/*` carries the velero and talos-backup S3 keys and the age public key (`## talos-backup`).

## local-path

### Traps

- **`allowVolumeExpansion: false # true in the cloud`**: local-path-provisioner has no expansion code, so `true` wedges any resize forever ([storage-config](../../bases/storage-config/README.md) `## local-path`). Real CSI StorageClasses expand natively: set `true` there. Workloads that stay on local-path keep the recreate-with-bigger-PVC path.
- **The `defaultVolumeType: local` annotation**: velero FSB skips hostPath PVs, and local-path defaults to hostPath; the annotation makes it emit `local` PVs, which FSB backs up natively (no CSI plugin). Cloud StorageClasses need it if local-path stays.

### Facts

- **Local-path is node-local with no replication**: a lost node is a lost volume. In the cloud it suits rebuildable state only (caches, scratch); durable data belongs on replicated storage or off-cluster S3. Decide the storage story before tuning local-path policy.
- **`volumeBindingMode: WaitForFirstConsumer`** (local default, carries over) is mandatory multi-node: volumes bind after scheduling, on the pod's node.
- **`reclaimPolicy` is snapshotted per PV at provision time**: a class change affects new PVs only; existing PVs keep theirs until patched. Keep `Delete` as the class default; `Retain` everywhere accumulates `Released` PVs. Protect the few volumes that matter with a separate `local-path-retain` class or a PV `persistentVolumeReclaimPolicy` patch. A PVC-level `spec.persistentVolumeReclaimPolicy` exists upstream (KEP-3939, alpha in 1.32, feature-gated); verify its status on the cloud's Kubernetes version before relying on it.

## velero

### Traps

- **Re-resolve `runAsUser: 1002` on any image change**: it was read from the image's `/etc/passwd` (USER `cnb` is non-numeric, so kubelet can't verify bare `runAsNonRoot`). The image has no shell: use `docker create` + `docker export`. The maintenance-Job hardening in `velero-values.yaml` otherwise carries over as-is.
- **Data-mover pods hardcode `TerminationGracePeriodSeconds: 0`** (velero source, no knob): wherever `require-graceful-termination` or any grace floor is enforced, the velero PolicyException carries that policy too. The exception matches the movers by the `velero.io/pod-volume-*` labels; the movers are sized by `node-agent-config`.
- **Shared-bucket prefix rule**: `objectStorage.prefix: velero` on the BSL and `S3_PREFIX` on talos-backup apply on any store; BSL validation rejects foreign top-level dirs.

### Facts

- **nodeAgent `privileged: true`** is local (node snapshots against docker volumes). Re-decide it in the cloud: verify a PodVolumeBackup completes without it, and narrow `allow-privileged-system-workloads` to match.
- **Retention carries over**: the `pvcs` Schedule's 72h TTL keeps at most 3 generations live.
- **RTO/RPO** in [runbooks/local/velero-backups.md](../../../runbooks/local/velero-backups.md) are local cadences; re-derive them against the cloud store.
- **Alerts** are O2 detectors (`## openobserve-sync`).

## velero volume-policy

### Traps

- **Never put `csi` in a `volumeTypes` skip rule**: it matches CSI-backed PVs too and skips every CSI PVC.

### Facts

- **The cloud overlay ships its own `ConfigMap/volume-policy`** in `backups`: the base `pvcs` Schedule references `resourcePolicy: configmap/volume-policy` (same name, exactly one data key, `version: v1`).
- **Rule order** (first match wins): the openobserve `pvcLabels` skip (if O2 keeps a PVC), the `emptyDir`/`ephemeral` skip, then a `snapshot` rule for the CSI classes (`storageClass: [<provider SC names>]` or `csi: {driver: <provider block driver>}`; verify the names on the cluster). A `snapshot` action overrides the base `snapshotVolumes: false` per volume.
- **Prerequisites**: velero `--features=EnableCSI`, the external-snapshotter CRDs and controller, one VolumeSnapshotClass per driver labelled `velero.io/csi-volumesnapshot-class: "true"`, and a `snapshotMoveData` decision (data mover to object storage, or snapshots left in provider block storage: the off-site/RPO question).

## talos-backup

### Traps

- **Re-generate the age keypair cloud-side**: the local private key lives in the local tfstate (`age_secret_key`, secrets module); never carry it over.
- **The image tag must carry upstream `b9fd478`+** (path-style wiring): release tags through `v0.1.0-beta.3` PUT virtual-host style against custom endpoints. The local haproxy recursion that exposed it is companion-only; the tag rule stands anywhere.

### Facts

- **The CronJob shape carries over** (Talos `ServiceAccount` CR → snapshot → zstd → age → S3), with the ctrl-patch prereqs (`## talos`) re-decided against a real quorum. Snapshotting one member of a 3-node quorum is fine (the read is serialized through the leader); verify which node the `default/talos` Service routes to.
- **S3 is TLS in the cloud**: minio-go then uses the system CA pool, so the platform root CA must reach the job container's trust store.
- **Restore**: the local `talosctl bootstrap --recover-from` drill (full quorum loss, 24h-old artifact) is the template. The cloud needs its own quorum-safe runbook: `--recover-from` targets one member, learner promotion must be verified on a real 3-node quorum, and the container-mode wipe mechanics are local-only ([runbooks/local/etcd-backups.md](../../../runbooks/local/etcd-backups.md)).

## quotas

### Traps

- **Re-audit and re-scope, never copy**: the local `ResourceQuota/compute` hard values are local-cluster numbers. The cloud namespace set differs (CI or ephemeral namespaces); re-derive from cloud evidence. Two `ResourceQuota/compute` objects folded into one namespace would both charge every pod: rename them.
- **The surge clause covers all four faces** (requests/limits × CPU/memory): a rollout surge pod of the namespace's largest Deployment must fit every face's headroom. The strimzi `limits.cpu` wedge is the precedent ([datastores-config](../../bases/datastores-config/README.md) `## quotas`). A quota-exceeded ReplicaSet doesn't self-heal when the quota rises: annotate the stuck RS.
- **ResourceQuota admission ignores kyverno PolicyExceptions**: an exception-exempt container with no resources is still denied by the quota, and only a LimitRange defaults it. Add a LimitRange per namespace in the cloud so bare containers get defaults under whatever admission runs there. Local precedent: `LimitRange/compute-defaults` in `observability`; mechanics in [runbooks/local/adding-a-workload.md](../../../runbooks/local/adding-a-workload.md).

### Facts

- **Starting evidence**: each `bases/<group>-config/README.md` `## quotas` (usage, VPA-shaped request sums, 7d P99s, surge fit). Trend-query mechanics (kubeletstats metric names, legacy names return empty): `prometheus_query --help`; CPU evidence is VPA targets plus the `cpu_audit` throttle check.

## vpa

### Facts

- **Port as-is**, including the recommendation floors (2m CPU / 10MB) and the CRDs in the chart's `crds/` dir (`install.crds: Create` / `upgrade.crds: CreateReplace`).
- **Every workload controller outside kube-system and flux-system carries an Off-mode VPA** (`<controller>.vertical-pod-autoscaler.yaml` in the group's `-config` dir): plain manifests, no chart coupling. A new workload gets a hand-written one ([autoscaling](../../bases/autoscaling/README.md) `## vertical-pod-autoscalers`).
- **Calibration gap**: kube-system and flux-system are excluded by design, so the local evidence has no cilium, coredns, or metrics-server rows. Their cloud sizing needs its own evidence pass (VPA or audit).

## cilium

### Traps

- **Values-only helm upgrades don't restart cilium-operator**: restart the deployment after any values change that gates an operator flag, or it keeps its old startup flags.
- **No CNP `authentication.mode`** (SPIRE mutual auth): deprecated in 1.20, removed in 1.21 (cilium/cilium#47132).

### Facts

- **Chart**: the latest stable 1.20.x. The local 1.20.2 pin is the host kernel 7.2 floor (`FnSetRetval` crash, cilium/cilium#48016); cloud nodes on a normal kernel take the current stable release.
- **`kubeProxyReplacement: true`** on both clusters (the Gateway API controller prerequisite); the Talos side is in `## talos`.
- **`k8sServiceHost` / `k8sServicePort`**: KubePrism, ports as-is on Talos (`## talos`).
- **Drop** `cgroup.autoMount.enabled: false` + `hostRoot` (the nodes are containers locally); use chart defaults.
- **`gatewayAPI.hostNetwork`** on `k8s-role/work` nodes publishes LB ports on the docker host; the cloud runs non-hostNetwork Gateway listeners behind a cloud LB.
- **`l2announcements`** only if the VMs share an L2 segment; otherwise the LB above.
- **Encryption stays wireguard**. Cilium's mesh mTLS (only on a GA release, with cert-manager- or SPIRE-managed CA material and real rotation) or app-level mTLS is a separate cloud decision.
- **Keep, validate under real traffic**: `ipam.mode: kubernetes`; re-audit sizing (tuned for idle test loads).

## kyverno

### Facts

- **JSON logging**: the knob is `features.logging.format: json` (top-level `logging:`, `config.logging:`, and `global.logging:` render `text`); the local values set it under `features:` ([policies](../../bases/policies/README.md) `## kyverno`). Leave the report-gating keys (`reporting`, `admissionReports`) at the chart defaults — defaults keep the validate PolicyReports flowing.
- **Commented markers**: the `# hostNetwork: true # remove in the cloud` lines in `clusters/local/policies/kyverno-values.yaml` are commented out; controllers run on the pod network, so there is no cloud action.
- **`policies` PSS labels** come from a local overlay patch (`clusters/local/namespaces/policies-pss-labels.patch.yaml`); the cloud inherits the label-free base namespace.
- **The webhook namespace exclusion** (kube-system, kube-public, kube-node-lease, flux-system, policies) carries over with the values — flux-system's exclusion is a deliberate posture decision (Deny on the flux controllers is a mutual heal loop with a flux-deployed kyverno; `## kyverno` in the policies README) — and with it the kube-system PDB rule (`## pod-disruption-budgets`).

## policies-config

### Facts

- **No blanket copy**: every PolicyException is scoped by namespace plus name prefix or label, and each needs its own keep/drop decision. The local overlay's `allow-hostpath-local-path-provisioner` and `allow-local-path-helper-pod` apply only if local-path stays.
- **`require-graceful-termination`** (`terminationGracePeriodSeconds >= 5`) carries over unchanged. The 1s system agents' exceptions (cilium, cilium-envoy, hubble-relay, tetragon) need a decision: locally fast node shutdown is the recovery path on throwaway containers; on cloud nodes with real etcd/quorum roles, re-verify that a 1s agent grace still fits a node draining real workloads.

## pod-disruption-budgets

### Traps

- **The GeneratingPolicy generates nothing in kube-system**: its fine-grained webhook inherits the kyverno `config.webhooks.namespaceSelector`, which excludes kube-system, on any cluster using that values shape. Multi-replica kube-system workloads need explicit PDB manifests ([policies-config](../../bases/policies-config/README.md) `## pod-disruption-budgets`).

### Facts

- **`auto-pod-disruption-budget-multi-replica` lands with the manifests**: every multi-replica Deployment/StatefulSet in flux-managed namespaces gets a PDB (maxUnavailable: 1), so cloud databases (cloudnative-pg et al.) need no per-workload PDB.
- **Verify after the first multi-replica database**: `kubectl get pdb -A`. The generate path is event-driven on create/update; `evaluation.generateExisting` covers pre-existing workloads. Charts shipping their own PDB get `pdb.kyverno.io/skip: "true"`.

## datastores

### Facts

- **Mirror the group and reuse the manifests as-is**: cloudnative-pg, valkey-operator, strimzi-kafka-operator, opensearch-operator; operators only, admission-clean, no local-only settings. opensearch-operator needs `dependsOn: certificates` (cert-manager webhook). Group traps: [datastores](../../bases/datastores/README.md).
- **The strimzi source is OCI** (`oci://quay.io/strimzi-helm`, public, no secretRef; [sources](../../bases/sources/README.md)). CRDs install from the chart's `crds/` with `install.crds: Create` / `upgrade.crds: CreateReplace`.
- **Single-purpose operators only**: one engine per operator; the rejected multi-engine operator is recorded in [runbooks/local/adopting-a-chart.md](../../../runbooks/local/adopting-a-chart.md).

## security

### Facts

- **Hardening tools are single-purpose**: tetragon (runtime), trivy-operator (static), kube-bench (episodic CIS); no multi-purpose posture operator. The hardening settings (explicit non-root uid/gid, roFS, caps drop, SA-token off) stay in the manifests, and `## Hardening deviations` in [manifests/README.md](../../README.md) is the baseline they audit against.

## tetragon

### Traps

- **`mount-tracefs` is a Talos-in-Docker workaround** (container-mode machined skips the pseudo-fs submounts): real Talos mounts tracefs, and the patch's fstype guard (`stat -f -c %t` = `74726163`) makes it a no-op. Remove-in-the-cloud candidate ([security](../../bases/security/README.md) `## tetragon`).
- **`disable-kprobe-multi`** is host-kernel-specific (kernel 7.2 rejects kprobe_multi attach for Override on `security_kernel_module_request`): drop it unless the cloud kernel shows the same attach failure (`## tetragon kernel` in the security README).

### Facts

- **Carries over**: chart from the `cilium` HelmRepository, the release values, the PSS-`privileged` `security` namespace, and `allow-tetragon-security-contexts` (namespace + `tetragon` prefix; the agent is privileged with hostPaths `/proc`, `/sys/fs/bpf`, `/sys/kernel/tracing` by design).
- **gRPC stays on node loopback** (`tetragon.grpc.address: localhost:54321`, reached by `kubectl port-forward`). Remote gRPC needs `tetragon.grpc.tls` (cert-manager or cronJob methods, client-cert enforcement); never plain TCP on a node IP.
- **LSM hooks**: the local linuxkit kernel lacks `bpf_lsm_*` BTF symbols; a cloud Talos kernel likely has working BPF-LSM (`kallsyms | grep bpf_lsm_`), which allows `lsmhooks:` policies. The kprobe-based policies apply unchanged.

## tetragon policies

### Traps

- **Option shapes**: `policy-mode` takes `enforce`/`monitor` (`enforcement`/`monitor_only` load_error on every agent); `spec.options` is a list of `{name, value}`, not a map. Mode changes are manifest edits, never `tetra tp set-mode`.
- **Every policy carries a `podSelector`**: with `enable-policy-filter: true`, a policy without one never reaches the export sink.
- **Kernel-modules split**: Override(EACCES) on benign module auto-load requests (every Go runtime probes missing modules on its first `socket()`, so Sigkill would kill arbitrary controllers). Talos denies `CAP_SYS_MODULE` to containers at runc create locally; re-verify on cloud nodes. If real module loads are reachable from pods, the Sigkill path is live-fire and the 1-day kill-alert watch per flip is mandatory.
- **`arg type: file` on `security_bprm_check` is a silent no-op** on any chart version: use `linux_binprm` and grep agent logs for `validation warning` after any new kprobe policy.

### Facts

- **Stage-1 observe policies** (`security-config/*.tracing-policy.yaml`, `monitor_only`) carry over as-is. Stage enforcement per namespace (`TracingPolicyNamespaced`) and watch for breakage before a cluster-wide `TracingPolicy`.
- **Exec deny-list remap**: scoping is per-policy `podSelector` over pod labels (the 1.7.1 CRD has no `Kube` namespace matcher; upstream `matchWorkloads` with `k8s:io.kubernetes.pod.namespace` is the cleaner shape after a bump). Match the cloud's actual release labels and re-verify `security_bprm_check` in the node kallsyms.

## tetragon events

### Traps

- **`tetragon_kill_events_total` does not exist**: `tetragon_enforcement_kill` reads `increase(tetragon_policy_events_total{policy=~'kernel-modules|exec-deny-list-.*|sensitive-host-paths'}[10m]) > 0` with no sustained window. On a chart bump past 1.7.1, move it to `tetragon_tracingpolicy_selector_actions_total`.
- **bprm_check enforcement events are pod-less** (attributed to the runc fork, namespace `""`), so the exporter denylist drops them from log sinks. The event surfaces are `tetra getevents -o json` (compact renders `❓ syscall <node> runc security_bprm_check`) and the metric.

### Facts

- **Log delivery**: `export-stdout` events land in the collector → O2 log pipeline; verify ingestion on day one (`## openobserve`).

## kube-bench

### Facts

- **Carry over the episodic shape**: `bench` scaffolds a one-shot Job (privileged PSS namespace + scoped PolicyException, deleted after). Pin the benchmark explicitly: kube-bench releases lag Kubernetes; check its `docs/platforms.md` on every bump. Method and triage ledger: [security](../../bases/security/README.md) `## kube-bench`.
- **Simpler on real nodes**: systemd unit paths, `/var/lib/etcd`, and full `/etc/kubernetes/pki` exist, so the local layout false-FAILs largely disappear. The authorization-config file form is Talos defaulting; re-verify it.
- **Real findings to track**: `--service-account-extend-token-expiration`, the scheduler/controller-manager bind addresses (`## talos`), `--kubelet-certificate-authority`.

## api-audit-log

### Facts

- **The 9-rule policy** (`cluster/local/nodes/files/audit-policy.yaml`) is the literal Kubernetes Policy body: on Talos 1.14 it moves verbatim into `KubeAuditPolicyConfig.configuration`; on 1.13-style inline config it stays under `cluster.apiServer.auditPolicy` (`templatefile` + `indent`).
- **Rotation**: `cluster.apiServer.auditLog` is not a 1.13 field; rotation uses the hardcoded apiserver defaults (`--audit-log-maxage=30`, maxBackup 10, maxSize 100), so nothing is set until 1.14.
- **Collection carries over**: the openobserve-collector agent's filelog path (ctrl toleration, `DAC_READ_SEARCH` on the 0700 audit dir) and the policy's `level: None` rules for machine heartbeats.

## openobserve

### Facts

- **S3**: local is plain-HTTP rustfs `http://s3.cloud.test` (region `local`, path-style); cloud `ZO_S3_*` needs the real TLS endpoint and region.
- **SMTP**: alert delivery is O2's built-in SMTP; `ZO_SMTP_*` (extraEnv) points at a real relay, with `ZO_SMTP_ENCRYPTION` likely `starttls` (or TLS on 465) instead of the local plain `""` on :25. `ZO_SKIP_SSRF_CHECKS` stays unset unless a destination points in-cluster.
- **Credentials**: the collectors inject `O2_AUTH_BASIC` from `secret/openobserve-credentials` and expand `${env:O2_AUTH_BASIC}` at startup. The cloud payload carries the key derived from the same email + password, never hand-encoded. A credential change needs a collector rollout restart; a stale secret silently 401s every export ([observability](../../bases/observability/README.md) `## openobserve-credentials`).
- **Graceful replacement only**: the `/tmp` emptyDir keeps normal pod churn safe; never force-delete or live-patch the pod (SQLite WAL corruption, upstream openobserve/openobserve#14590).
- **Retention 10d** is a local choice; re-decide it.
- **JSON at the source wherever a knob exists** (velero `configuration.logFormat`, metrics-server `--logging-format=json`, kyverno `features.logging.format` per `## kyverno`); knob-less components (cilium, cert-manager, local-path) are normalized by the collector pipeline, and lines stay app-native.
- **Verify log delivery from day one**: check O2 stream ingestion (`k8s_logs`, `k8s_audit`, `k8s_events`) after the first collector rollout.
- **Traces** land on the gateway collector's OTLP receivers. Architecture, chart traps, and sizing: the observability README (`## openobserve*`, `## openobserve-collector*`).

## openobserve-sync

### Traps

- **`POST /api/{org}/<stream>/_json` is logs-only**: metrics streams seed via `POST /api/{org}/ingest/metrics/_json`, or a phantom logs stream breaks alert creation.

### Facts

- **The Job is the cloud's template** (`bases/observability-config/openobserve-sync/`): destination, stream, dashboard, and alert JSONs. Alerts live inside O2 and mail via O2 SMTP; there are no notification Provider/Alert objects. Its image needs a real registry (`## registry`).
- **Velero detectors**: partial-failure counter, last-success staleness with an absence arm (`velero_backup_stale`: `… or absent_over_time(…{schedule="pvcs"}[26h])`, so a never-fully-succeeded schedule alerts), repo maintenance, deletion failure, BSL unavailable. Semantics: [observability-config](../../bases/observability-config/README.md) `## openobserve-sync alerts`.
- **SLO burn alerts**: the cilium datapath fast/slow burn detectors (multiwindow pairs) sync from the same template. PromQL recording rules, if the cloud adds any, are named `slo:<service>:<sli>:rate<window>` (underscores, not `-`) and route on an `slo: "true"` label.

## openobserve-collector

### Traps

These hold for any operator-generated collector the cloud might run instead:

- An operator that auto-creates a CR's ClusterRole collides with a hand-written same-named one.
- A schema-less CRD (`x-kubernetes-preserve-unknown-fields`) passes `cr_validate` with invented fields the operator silently drops: verify the rendered workload (`kubectl get sts -o jsonpath='{.spec.template.metadata.labels}'`).
- Multi-replica families scrape via the **endpoints role** (`__meta_kubernetes_endpoint_port_name`), not the service-role label.
- A config-CM edit doesn't restart collector pods (rollout restart); keep-rules selecting on release-name instance labels make release names load-bearing.
- Don't split metrics across two collectors for symmetry: a local split duplicated 16 scrape families and masked a wedged collector for ~45m while `up` stayed green.
- Gate operator-managed CRs with `healthCheckExprs` ready conditions.

## access

### Facts

- **Keep non-admin services off the admin domain**: use a dedicated `admin.<domain>` zone with its own Gateway listener and a nested-wildcard cert; host-scoped cookies contain the proxy credential only if no third-party host shares the domain ([access](../../bases/access/README.md) `## oauth2-proxy`).
- **Revisit cookie lifetime**: the oauth2-proxy default is 168h with refresh disabled; consider a shorter `cookie_expire`.
- **Issuer**: `oidc_issuer_url` points at the cloud IdP (`## auth`), keeping its trailing slash if the IdP is Rauthy. Rotate the cookie secret on any IdP change (stale sessions survive an issuer swap).
