# storage

The rustfs S3 companion: object store for the flux manifests bucket, openobserve data, and backups.

## storage

### Traps

- **The data volume must be chowned to 10001.** Rustfs data lives in the `platform-storage-data` volume (mounted at `/data`), not the container layer. `null_resource.storage_volume` chowns it to `10001:10001` (the `rustfs` uid, not angos's 65534) before first mount; a fresh volume is root-owned and the first write fails EACCES. The volume survives container and terraform destroys.
- **Changing the `buckets` list recreates the container** (`conf/outputs.tf`; it feeds `RUSTFS_BUCKETS`). The data survives on the volume and provisioning only adds the new bucket. Removing a bucket from the list does not delete its data; remove it by hand (the `rustfs-ops` skill).
- **Consumer credentials must match the provisioned users.** Each bucket gets the user `<bucket>-user` with password `password` (rustfs requires ≥8 chars, hence the `-user` suffix); the `secrets` module's payloads must carry the same values.
- **The container has no memory cap.** A 2G limit was OOM-killed under S3 bursts, and an object-store working set isn't worth guessing locally. The docker host's OOM killer is the backstop, so a rustfs excursion risks a neighboring container instead of rustfs itself.

### Facts

- **Endpoints** (`10.0.128.3`): S3 API `:9000` as `s3.cloud.test`, console `:9001` as `storage.cloud.test` (enabled for browsing buckets), both through the LB.
- **Image**: custom (`Dockerfile`), rustfs plus the `rc` CLI, which the entrypoint needs to create buckets, users, and policies at boot.
- **Boot sequence** (`scripts/entrypoint.sh`): rustfs starts in the background; `rc` polls readiness (30 × 1s); for each bucket in `RUSTFS_BUCKETS` it creates the bucket (`--ignore-existing`), adds or verifies `<bucket>-user`, and creates and attaches `<bucket>-policy` (Get/Put/Delete/List on that bucket only); then it waits on the server PID. Every step is idempotent, so a recreate against a provisioned volume is non-destructive.
- **Healthcheck** (`scripts/healthcheck.sh`): `rc ready main`, healthy once the S3 API answers; `wait = true` holds the terraform resource until then.
- Observed peak memory: 287Mi.
