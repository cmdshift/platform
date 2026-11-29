# sync

The manifests pipeline's mirror loop: it copies the repo's `manifests/` tree into rustfs's flux bucket, which the cluster's flux Bucket source polls.

## sync

### Traps

- **It is the only writer to the flux bucket** (the single-writer rule; the `rustfs-ops` skill). It is what makes "edit a manifest → cluster converges" work with no `kubectl apply`.
- **The loop is a 5s full re-mirror, not inotify.** A dropped inotify event (macOS bind mounts drop them) wedged the pipeline until a manual restart; the poll self-heals any dropped change on any host. The ≤5s latency is invisible next to the Bucket source's poll, and `sync_wait`/`flux_wait` force an immediate pull when waiting on a change.
- **There is no restart policy, by design.** Failures stay in the loop and are logged: `rc` stdout is dropped (it prints a success line every pass), and a failed pass prints `mirror failed; retrying` on stderr.

### Facts

- **Container**: `sync-cloud-test` (`10.0.128.8`, no service hostname), a custom image with only the `rc` CLI (`Dockerfile`). `scripts/mirror.sh` is uploaded at create and is the entrypoint.
- **Each pass**: `rc alias set`, then `rc mirror --overwrite --remove` of the bind-mounted tree (`/tmp/manifests`) into `main/<bucket>/manifests/`, then `sleep 5`. `--remove` makes it a true mirror: repo deletions reach the bucket, so flux prunes deleted objects, and partial state self-heals every pass.
- The `manifests/` bind mount is read-only, so the container can't write the tree.
- The endpoint is `s3.cloud.test` with the flux bucket credentials from the `secrets` module.

### Sizing

- **Memory 64Mi**: the `rc` client is tiny; the work is network I/O.
