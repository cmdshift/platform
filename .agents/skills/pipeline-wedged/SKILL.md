---
name: pipeline-wedged
description: Manifest edits not reaching the cluster — workloads keep running but nothing applies or prunes. Decision tree over the sync container, the flux Bucket source, and the root kustomization, including the NEVER-delete list. Use when local changes stop propagating.
---

# GitOps pipeline wedge

The chain: local file → sync container (full `rc mirror --overwrite --remove` every 5s) → `flux` bucket on rustfs → `Bucket/main` source → root `Kustomization/local` → children. Find the break stage by stage.

## 1. Sync container

```
docker ps                            # sync-cloud-test (and cloud-test, the load LB) up?
docker logs sync-cloud-test --since 10m
rustfs ls main/flux --recursive      # compare against the local tree
```

- The 5s full re-mirror self-heals a missed change in one pass, so a stale bucket means the container stopped (`docker restart sync-cloud-test` restarts the loop) or rustfs is down (stage 2).
- Healthy logs are silent; `mirror failed; retrying` = rustfs down or bad credentials.

### Traps

- **A stopped companion is silent for hours**: the `load` LB serving s3.cloud.test (container `cloud-test`) OOM-killed (exit 137) under sustained S3 traffic, `Bucket/main` failed "no route to host", and the cluster kept running the last-delivered config with everything Ready. If `sync_wait` hangs, `docker ps` before digging into flux. Recovery: `docker start cloud-test` + `flux reconcile source bucket main`, then verify the CM content landed, not just `sync_wait` convergence.

## 2. Bucket source

```
kubectl -n flux-system get buckets.source.toolkit.fluxcd.io main
```

Ready=False = source-controller can't fetch: bad credentials (`bucket-credentials` secret, from the ExternalSecret in `flux-config/`), wrong endpoint, or the storage container is down (`docker ps` / `docker logs storage-cloud-test`).

## 3. Root kustomization

```
flux_wait -c                                     # failing groups + messages, no reconcile
kubectl -n flux-system get kustomization local   # or describe for the full condition
```

Bucket Ready but root not reconciling = apply failure → `reconcile-stuck` skill.

## If the pipeline's own spec is broken

A bad path, sourceRef, or endpoint pushed to the root Kustomization or Bucket means nothing can apply the fix. This is the **only** sanctioned live edit:

```
kubectl -n flux-system edit kustomization local    # or: edit bucket main
```

`opencode.jsonc` denies `kubectl edit` for agents, so hand this command to the human. The `flux-config` kustomization manages both objects: fix the manifest too; the live edit holds until it converges.

## NEVER delete these

- **`Kustomization/local`**: `deletionPolicy: Orphan` makes a delete orphan the tree, and its absence stops all reconciliation.
- **`Bucket/main`**: no source, no pipeline.
- **The sync container's `/tmp/manifests` mount or the `flux` bucket's contents**: the sync mirror is the only writer.

## Full detail

[runbooks/local/pipeline-wedged.md](../../../runbooks/local/pipeline-wedged.md)
