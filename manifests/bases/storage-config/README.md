# storage-config

Config for the [storage](../storage/README.md) group: the two StorageClasses, the namespace ResourceQuota, and the provisioner's Off-mode VPA.

## storage-config

### Facts

- **VPA**: `local-path-provisioner`, Off mode ([autoscaling](../autoscaling/README.md)).
- **No `healthCheckExprs`**: a StorageClass has no status to gate on.
- **First-reconcile blip**: when classes move between groups, flux prunes them from one and the other recreates them ~5s later; harmless under WaitForFirstConsumer.

## local-path

### Traps

- **`allowVolumeExpansion: false # true in the cloud`** on both classes: local-path-provisioner has no expansion support, and non-CSI external provisioners can't expand regardless. The API accepts `true`, but nothing acts on it, so a PVC resize hangs forever. The local resize path is recreating the PVC at the larger size (velero FSB restore for the data). The cloud CSI side is in [clusters/cloud/notes.md](../../clusters/cloud/notes.md).
- **`defaultVolumeType: local` is required for backups**: it makes local-path emit `local` PVs instead of hostPath. Velero FSB skips hostPath PVs, and kubelet emits no `kubelet_volume_stats_*` series for them (silently absent, no error anywhere). The annotation affects new PVs only; existing hostPath PVs stay hostPath until recreated ([backups](../backups/README.md), [runbooks/local/velero-backups.md](../../../runbooks/local/velero-backups.md)).

### Facts

- **`local-path`** (default class): `WaitForFirstConsumer`, `reclaimPolicy: Delete`. The cloud rationale for both is in the cloud notes.
- **`local-path-immediate`**: the same with `volumeBindingMode: Immediate`. The `volume-policy` fs-backs-up both classes.

## quotas

### Sizing

- **`storage.resource-quota.yaml`**: requests 100m/200Mi, limits 500m/400Mi, 4 pods; 2× request-sum headroom. Audit: VPA target 35Mi, P99 21Mi, surge fit clean.
