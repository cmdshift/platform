# backups

Velero (with its node-agent and kopia repo maintenance) and talos-backup (etcd snapshots). The Schedule, volume policy, BSL, quota, and VPAs live in [backups-config](../backups-config/README.md). Velero operations (nightly check, drills, restore shapes, CLI quirks): the `velero-ops` skill and [runbooks/local/velero-backups.md](../../../runbooks/local/velero-backups.md). Etcd snapshot operations: [runbooks/local/etcd-backups.md](../../../runbooks/local/etcd-backups.md).

## backups

### Traps

- **Every writer to the `backups` bucket owns a distinct top-level prefix, and nothing but velero writes under `velero/`**: velero's BSL validation (`IsValid`) rejects any directory under the BSL root it doesn't own. A foreign top-level dir marks the BSL `Unavailable`, and every backup then lands `FailedValidation` (`velero_bsl_unavailable` and `velero_backup_failed`'s validation arm fire). Velero owns `velero/` (BSL `objectStorage.prefix`), talos-backup owns `talos/` (`S3_PREFIX`).
- **Delete backups with `velero backup delete --confirm`**, never `kubectl delete backup`: backup-sync resurrects the Backup CR from storage within minutes.

### Facts

- **Endpoints are per-cluster**: the BSL points at rustfs (`s3.cloud.test`, bucket `backups`) and the talos-backup CronJob's S3 scalars are `${VAR}` tokens; the cloud values are in [clusters/cloud/notes.md](../../clusters/cloud/notes.md).

## velero

### Traps

- **`node-agent-config` ships in `backups/`, not `backups-config/`**: velero exits at startup if the ConfigMap named by `--node-agent-configmap` is missing, and `backups-config` dependsOn `backups`, so in the config group it is a circular wedge on fresh rebuilds.
- **FSB silently skips hostPath PVs**: PVCs back up only as `local` PVs (the `defaultVolumeType: local` StorageClass annotation, [storage-config](../storage-config/README.md)). A hostPath regression shows as PodVolumeBackups going empty, not as an error.
- **arm64 kopia list cache never expires on velero 1.18.x** (velero-io/velero#10614; fixed in ≥1.19.0 by velero-io/velero#10637): expired-backup deletions eventually fail with `BLOB not found` or silently orphan kopia snapshots, while every BackupRepository stays `Ready`. Signal: `velero_backup_deletion_failed`; check: `kopia_verify`. Policy on 1.18: accept and detect; on a failure, one human-approved server restart, then `velero backup delete --confirm` within minutes; no scheduled restart. Orphaned snapshots persist until a repo reset (runbook: "Resetting a kopia repo").
- **`kopia_verify`'s image pin follows the kopia `replace` line in velero's `go.mod`**; re-check it on every velero bump.
- **Data movers**: the data-mover PolicyException matches the temporary hosting pods by the `velero.io/pod-volume-*` labels (their names derive from the PVB/PVR, with no usable prefix). Velero hardcodes `TerminationGracePeriodSeconds: 0` on them with no upstream knob, so the exception also covers `require-graceful-termination`.

### Facts

- **nodeAgent `privileged: true`** is local-only: node snapshots against docker volumes (cloud action in the cloud notes). The node-agent runs on the work nodes only; ctrl-node pod volumes are out of backup scope.
- **`--node-agent-configmap=node-agent-config`** sizes the data-mover pods: 50m/1000m CPU, 256Mi/512Mi memory.
- **Metrics** `enabled` (:8085; the collector scrapes the metrics Service); `logFormat: json` (platform convention).

## velero maintenance jobs

### Traps

- **Velero builds the kopia maintenance-job pod spec internally** (`pkg/repository/maintenance` buildJob) with no securityContext or resources of its own, and kyverno denies such Jobs silently: the velero PolicyException doesn't cover them, and only Warning events every ~5m show it. The hardening lives in `velero-values.yaml` instead of an exception.
- **`runAsUser: 1002` is image-derived**: the image (paketobuildpacks/run-jammy-tiny base) declares USER `cnb`, and kubelet rejects bare `runAsNonRoot: true` against a non-numeric user (`container's runtime user not verifiable`). `cnb` is uid 1002/gid 1000 in the image's `/etc/passwd`. Re-resolve it when the image changes base or user; the image has no shell or coreutils, so read it with `docker create` + `docker export`, not `kubectl exec`.
- **Pod SC stays pod-legal**: the chart renders the pod-level securityContext into its CRD-upgrade hook Jobs too, so `allowPrivilegeEscalation` and `capabilities` (container-only fields) live in `containerSecurityContext`.

### Facts

- **v1.18 maintenance-job pods copy the velero Deployment's pod and container securityContext**, so `podSecurityContext` (`runAsNonRoot`, `runAsUser: 1002`, seccomp RuntimeDefault) + `containerSecurityContext` (APE false, caps drop ALL, seccomp) harden the server and the Jobs at once.
- **Plugin init container** (`velero-plugin-for-aws`): sets its own `securityContext` (APE false, caps drop ALL). The node-agent keeps the chart's root (`runAsUser: 0`) on purpose; that root is the PolicyException-covered deviation.
- **Resources** come from `configuration.repositoryMaintenanceJob.repositoryConfigData.global.podResources` (cpu 50m/1000m, mem 256Mi/512Mi, like the data movers): the Jobs default to BestEffort, which `require-resource-limits` denies. `keepLatestMaintenanceJobs: 3`.

## velero sizing

### Sizing

- **Server**: request 448Mi = observed burst 387Mi × 1.16 (7d P99 309Mi; an instant 387→154Mi within 15min, so bursty). P99 × 1.2 (384Mi) sits below the burst, which is the eviction-risk driver. The 512Mi limit absorbs kopia repo-maintenance spikes and is deliberately not 1.5×: a 1.5× limit (132Mi) OOM-killed the server during kopia repo prep, verified across a full failure cycle. VPA target 488Mi is the recorded upper bound.
- **node-agent**: busiest node-agent 51Mi steady; 88Mi = observed × 1.2.
- **No VPA for talos-backup**: VPA `targetRef` supports pod controllers only, so the recommender never emits for a CronJob ([autoscaling](../autoscaling/README.md)).

## talos-backup

### Traps

- **Explicit `S3_PREFIX: talos`**: without it the image derives the key from `CLUSTER_NAME` and PUTs at the bucket root, which breaks velero's BSL validation (the prefix rule above). `S3_PREFIX` is the image's only path knob; the object key is `<S3_PREFIX>/<CLUSTER_NAME>-<ts>.snap.zst.age`.
- **The image tag must carry upstream `b9fd478`** (path-style for custom endpoints), hence the SHA-suffixed `v0.1.0-beta.3-10-gb9fd478`. Every release tag through beta.3 PUTs virtual-host style (`backups.s3.cloud.test`), which the companion LB can't route: an unmatched Host self-recursed the haproxy into an OOM (25k conns, exit 137).
- **Machine-config prereqs live in `cluster/local/nodes/templates/ctrl.tftpl.yaml`**: `kubernetesTalosAPIAccess.allowedRoles` carries `os:etcd:backup` and `allowedKubernetesNamespaces` lists `backups` (for SA-secret consumption; the list doesn't gate image pulls). Editing that template means a full rebuild.
- **The SA controller names the issued secret after the CR** (`talos-backup`), not `talos-backup-secrets` as the upstream sample shows; the CronJob mounts that name.

### Facts

- **Shape**: CronJob 04:00 daily (after velero's 03:00; the pipelines stay independent): `talosctl etcd snapshot` via a Talos `ServiceAccount` CR (`os:etcd:backup`), zstd, age-encrypted, pushed to rustfs `backups/talos/`. The image rides the wildcard registry mirror.
- **Jobs age out 24h after finishing** (`ttlSecondsAfterFinished: 86400`): `job_failed` is a level signal, so a retained failed Job re-alerts hourly. Run logs persist in O2 `k8s_logs`; the history limits stay as upper bounds.
- **age keypair** is terraform-generated (`age_secret_key`, secrets module, provider `clementblaise/age`); the private key lives in tfstate only. The secrets-server payload carries the public half as `AGE_RECIPIENT_PUBLIC_KEY`, mapped onto the image's `AGE_X25519_PUBLIC_KEY`.
- **S3 creds** reuse the `backups-user` rustfs identity (payload `backups/talos-backup-s3-credentials`), scoped R/W/L/D to the `backups` bucket.
- **Tokens**: `CUSTOM_S3_ENDPOINT` / `AWS_REGION` / `CLUSTER_NAME` are `${S3_ENDPOINT}` / `${AWS_REGION}` / `${CLUSTER_NAME}`, substituted by the `backups` Kustomization CR (`## ${VAR} tokens` in [manifests/README.md](../../README.md)); locally `http://s3.cloud.test` / `local` / `local-test`. Plain HTTP needs no CA mount; a TLS endpoint needs the platform root CA in the container's trust store.
- **Restore is drilled**: full quorum loss → `talosctl bootstrap --recover-from` with a 24h-old artifact → members rejoined, cluster re-converged (procedure and landmines: the etcd-backups runbook). The drill ran on a 3-ctrl topology; the cluster runs one ctrl node, so the live re-drill waits for an HA topology, and the runbook carries the single-ctrl adaptation.

### Sizing

- Observed post-snapshot usage: 11m CPU, 36Mi; an 88MiB etcd stream compresses and encrypts to 16MiB in ~40s. Requests stay at 50m/64Mi (job convention), limits 500m/256Mi.
