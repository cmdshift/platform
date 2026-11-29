# backups-config

Config for the [backups](../backups/README.md) group: the `pvcs` Schedule, the namespace quota and VPAs (base), and the cluster overlay's volume policy, BSL, and ExternalSecrets (`clusters/local/backups-config/`). Velero sizing evidence lives in the backups README.

## backups-config

### Facts

- **ExternalSecrets** (overlay): `velero-s3-credentials`, `talos-backup-s3-credentials`, `talos-backup-age-public-key`, from the secrets-server `backups/` paths. `velero-s3-credentials` is the house shape for ExternalSecrets ([secrets-config](../secrets-config/README.md)).

## pvcs

### Traps

- **Unmatched volumes fall back to FSB loudly**: `defaultVolumesToFsBackup: true` stays on as the fallback for volumes no policy rule matches, with errors and warnings instead of a silent skip. This deliberately deviates from upstream's "don't mix" advice.

### Facts

- **Schedule `pvcs`**: daily 03:00, all namespaces, `snapshotVolumes: false`, `ttl: 72h`, `storageLocation: default`. Volume scope comes from `resourcePolicy: configmap/volume-policy`.
- **Retention keeps at most 3 generations live**: the 72h TTL on a daily schedule bounds each backup's lifetime to 3 days.

## volume-policy

### Traps

- **The volume policy outranks pod annotations**: an `fs-backup` rule re-includes volumes a pod lists in `backup.velero.io/backup-volumes-excludes`. The first matching rule wins, so skip rules go first.
- **Never put `csi` in a `volumeTypes` skip list**: the type also matches CSI-backed PVs.
- **Strict decode**: velero reads the policy per Backup at validation time. A missing or malformed policy makes that Backup `FailedValidation`, not a startup crash (`velero_backup_failed`'s validation arm fires).
- **It must never move to a group that applies later than the Schedule**. Unlike `node-agent-config`, it lives with the Schedule safely, because a missing policy fails Backups, not velero's startup.

### Facts

- **Rules, in order**: skip the openobserve PVC (by `pvcLabels`; it is rebuildable); skip `emptyDir`/`ephemeral` scratch (this also keeps ctrl-node pod volumes, which no node-agent serves, from being attempted); fs-backup `local-path` and `local-path-immediate` PVCs.
- **One whole policy per cluster** under the same name in the cluster overlay, like the BSL.

## backup-storage-location

### Traps

- **The BSL pins an owned top-level prefix** (`objectStorage.prefix: velero`): without it velero's `IsValid` rejects every other top-level dir in the bucket; talos-backup's dir made the BSL `Unavailable` and silently skipped every schedule fire (the shared-bucket rule in the backups README).

### Facts

- **`default`** (overlay): provider `aws`, bucket `backups`, `s3Url: http://s3.cloud.test`, `s3ForcePathStyle`, region `local`, credential `velero-s3-credentials` key `default`.

## quotas

### Sizing

- **`backups.resource-quota.yaml`**: requests 300m/2000Mi, limits 8/3500Mi, 12 pods. It covers velero + the node-agents, and the pods count leaves room for kopia maintenance Jobs.
- **Steady face**: 624Mi/2000Mi requests (velero 448Mi + 2 × 88Mi node-agents).
- **Surge face**: 1648Mi/2000Mi with 3 concurrent data-mover staging pods (256Mi request / 512Mi limit each, `node-agent-config`) + one kopia maintenance-job burst; maintenance bursts observed ≤91Mi.

## vertical-pod-autoscalers

### Facts

- **`velero`** (Deployment) and **`node-agent`** (DaemonSet), Off mode.
- **The `velero` VPA's status lists a `node-agent` containerRecommendation** although the Deployment has no such container: the node-agent DaemonSet pods carry the Deployment's selector labels (`app.kubernetes.io/name` + `app.kubernetes.io/instance: velero`), so the recommender folds their samples in. Benign: `updateMode: Off` applies nothing, and node-agent sizing reads its own VPA (DaemonSet targetRef, distinct `name: node-agent` selector). No manifest fix; removing it would need a selector-mismatch hack.
- **No VPA for the talos-backup CronJob**: VPA `targetRef` supports pod controllers only; job sizing stays on convention minimums (the `resource-sizing` skill).
