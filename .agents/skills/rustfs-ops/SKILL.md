---
name: rustfs-ops
description: rustfs S3 (rc CLI in the storage container) — rm --recursive no-ops, ls needs --recursive, bulk deletes, provisioning, flux single-writer rule. Use for S3, buckets, object storage. Runs in a subagent; the root agent dispatches it, never loads it.
---

# Rustfs operations

The out-of-cluster S3: docker container `storage-cloud-test`, endpoint `s3.cloud.test` via haproxy. The `rc` CLI runs inside that container; use the `rustfs` wrapper (admin alias `main` preset). Detail: [runbooks/local/rustfs-operations.md](../../../runbooks/local/rustfs-operations.md).

```
rustfs ls main/flux --recursive
rustfs cat main/flux/manifests/README.md | grep <marker>
rustfs object remove main/backups/<key>
```

Without the wrapper: `docker exec storage-cloud-test sh -c 'rc alias set main http://localhost:9000 rustfsadmin rustfsadmin && rc <command>'`

## CLI quirks

- **`rc rm --recursive` silently removes nothing** (exits 0, reports success); v0.1.38 also prints a deprecation hint pointing at `rc object remove`. Use `rc object remove <key>` per object, or `rc mirror --remove` for bulk.
- **`rc ls` shows a prefix's contents only with `--recursive`.**
- **Deletion/resurrection races** can make a removal look successful: re-list to verify.
- **Bulk delete**: `rustfs ls <prefix> --recursive | awk '{print $NF}' | sed 's#^#main/<bucket>/#' | xargs -n 100 rustfs object remove` (keys print bucket-relative). `--dry-run` one key first, then re-list twice. Kopia repo reset: the velero-backups runbook.
- **`rc du` sizes prefixes** (v0.1.38: the default is a recursive live S3 listing, `Source: client_scan`; the old bucket-level snapshot default is gone): `--snapshot` returns last-scanner totals and errors rc=5 until the scanner has completed a cycle since container start; `--fallback` is snapshot-first; `--versions` counts historical versions. Directory targets match whole directories — `rustfs du main/backups/tal` fails not-found instead of prefix-matching into `talos/`.
- **The `backups` bucket is unversioned**: removals are final.

## Large listings and the O2 CLI

- **Large-subtree listings are the companion's weak spot**: the full `openobserve/files/` recursive listing times out on key count. **A bare-text `Forbidden` 403 is the load LB's reject path, not rustfs IAM** (IAM denials are XML `AccessDenied`): a request head stalling past the LB's `tcp-request inspect-delay` expires the inspection and the head passes through unrouted to `http_reject_backend` ([load README](../../../cluster/local/load/README.md) `## routing`). LB log lines can't separate rejects from benign flux-poll 403s — the `http_reject_backend` `hrsp_4xx` stats delta is the discriminator. Keys that 404 on HEAD are O2 compaction TOCTOU on same-day files, not stale metacache. Don't patch the client: scope the prefix smaller, or stop and flag the endpoint.
- **Out-of-cluster O2 CLI** (docker, companion network) requires `ZO_LOCAL_MODE_STORAGE=s3`; without it the listing reads the local data dir and returns 0 files with no error.
- **Corrupt `.ttv` files block `recover-file-list`**: the CLI dies on the first bad footer (`Parquet error: Invalid Parquet file. Corrupt footer`, no filename) and has no skip flag. `.ttv` is O2's `PFA1` container (`PFA1` header and trailer, inner parquet), so magic-byte screening is useless: valid and corrupt files share bookends. Locate them with per-hour-prefix dry-runs: the last printed `N <file>` line plus the next, unprinted key is the corrupt file. Corrupt sets cluster by date. `index/` and `mindex/` entries are optional on v1.1.2 (full-text `str_match` and PromQL work without them; O2 scans), so waiving those prefixes is a valid disposition.

## Provisioning model

- **Source**: the container entrypoint provisions buckets, users, and policies from the `buckets` list in `cluster/local/conf/outputs.tf`: user `<name>-user`, password `password`, scoped R/W/L/D policy per bucket.
- **Changing the list recreates the container**, non-destructively: data persists on the `platform-storage-data` volume and provisioning is idempotent.
- **Removing a bucket from the list orphans its data** on the volume: clean up by hand with `rustfs object remove` per key.

Buckets: `flux` (GitOps source), `backups` (velero under `velero/`, talos-backup under `talos/`), `openobserve` (O2 parquet data).

## The flux bucket: single writer

Only the sync container writes it (`rc mirror --overwrite --remove` from the bind-mounted `manifests/` tree). If contents look wrong or stale, don't edit the bucket: fix the local files, or restart the sync container for a full re-mirror (the `pipeline-wedged` skill).
