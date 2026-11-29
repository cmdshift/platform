# crds

Upstream CRD child kustomizations, installed ahead of the operators that use them: `cnpg-crds` (cloudnative-pg) and `gateway-api`.

## crds

### Traps

- **Never prune CRDs**: deleting a CRD destroys every CR of that kind cluster-wide (Gateway/HTTPRoute, Cluster/Backup). Each child runs `prune: false`, so upstream CRD churn between releases never deletes a kind.
- **Deleting a child Kustomization object cascades its CRDs**: the finalizer GCs all managed inventory on object deletion even with `prune: false` (which governs drift removal during reconcile, not deletion); a removed child took its CRDs down with it, verified live. So anything that deletes a child object destroys every CR of its kinds. The `crds` group itself runs `prune: false`, so dropping a child from its list leaves the object in place; a hand delete cascades. Any change to this group's children is a coordinated CRD-lifecycle event, never incidental cleanup.
- **Keeping CRDs but unmanaging them**: remove the CRD files from the child's own `resources:` list. The object survives, and `prune: false` doesn't drift-prune them.

### Facts

- **Only charts that render CRDs from `templates/` need an entry here** (cloudnative-pg, whose CRDs overflow the 1MB release secret). Charts with CRDs in `crds/` (valkey, strimzi, vpa) install them with the release, outside the release secret; CRD upgrades need the HelmRelease's `install.crds: Create` + `upgrade.crds: CreateReplace` (flux defaults to create-only).
- **Kustomization CR** (`clusters/local/crds.yaml`): dependsOn `sources`, `prune: false`, `wait: true`. `cnpg-crds` also waits on `sources`; both children run `wait: true`, `timeout: 2m`.

## cnpg-crds

### Traps

- **Lockstep tag**: the `cloudnative-pg-crds` GitRepository tag (`manifests/sources/`) moves with the cloudnative-pg chart's appVersion; the CRDs must match the operator's API surface.

### Facts

- Path `./config/crd` of the upstream repo at the pinned tag; no vendored files.

## gateway-api

### Facts

- Path `./config/crd/standard` of the `gateway-api` GitRepository: the standard channel only. Cilium's Gateway API controller consumes it.
