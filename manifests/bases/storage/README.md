# storage

local-path-provisioner. The StorageClasses, quota, and VPA live in [storage-config](../storage-config/README.md).

## storage

### Traps

- **`storage` Ready does not imply the StorageClasses exist**: they live in `storage-config` (dependsOn `storage`). Any group naming `storageClassName: local-path*` depends on `storage-config`, not `storage` (today: `observability`, `backups`, `scanning`).

### Facts

- **Split invariant**: the operator install lives in `storage`, its config objects in `storage-config`, like every X / X-config pair.

## local-path-provisioner

### Traps

- **The helper pod image must not be `:latest`** (`helperImage.tag` is pinned): admission denies `:latest`, which silently breaks all PVC provisioning.
- **The helper pod runs `/bin/sh /script/setup`** (provisioner-hardcoded, in the v0.0.37 source): `allow-local-path-helper-pod` in `policies-config/` excepts it from `deny-shell-entrypoint`, or every PVC create and delete is admission-denied.
- **Runtime enforcement is a no-op for the helper**: it shares the provisioner's `app.kubernetes.io/instance` label, so `exec-deny-list-storage` scope-matches it, but its shell exec escapes pod-scoped enforcement (container-init gap). Accepted posture: the admission layer excepts it explicitly.
- **Fresh dirs are world-writable (0777)** so non-root workloads can write their PVCs; data written root-owned before needs a one-time chown (helper-pod pattern).

### Facts

- **Chart** from the `local-path-provisioner` GitRepository ([sources](../sources/README.md)); `storageClass.create: false` (the classes are hand-written in storage-config); data under `/var/mnt/local-path-provisioner` on every node.
- **No volume expansion**: the v0.0.37 source has only `create`/`delete` ActionTypes, with no resize code (`## local-path` in storage-config).

### Sizing

- Provisioner: 10m/35Mi requests, 100m/53Mi limits (VPA 35Mi).
- `helperPod.resources` 48Mi/72Mi: transient one-shot pods, no VPA target.
