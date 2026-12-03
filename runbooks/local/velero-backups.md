# Velero backup operations

The `velero-ops` skill holds the procedure: morning check, delete trap, restore shapes, data-path drill, CLI quirks. This runbook holds the facts and lessons behind it, plus the integrity, repo-reset, BSL-drill, and OpenObserve-recovery procedures the skill points at. Etcd snapshots are a separate pipeline (talos-backup, 04:00): [etcd-backups.md](etcd-backups.md).

## Architecture

- **Storage**: BSL `default` (`manifests/clusters/local/backups-config/default.backup-storage-location.yaml`) → rustfs bucket `backups`, prefix `velero/`, at `s3.cloud.test`. User `backups-user` comes from the secrets-server payload `backups/velero-s3-credentials` (secret key `default`); egress rides the backups CNP's `toFQDNs: s3.cloud.test` rule. talos-backup owns `talos/` in the same bucket (the prefix rule: [backups README](../../manifests/bases/backups/README.md) `## backups`).
- **Nightly**: Schedule `pvcs`, 03:00, all namespaces, volume policy `volume-policy` (fs-backup for `local-path` PVCs; scratch and openobserve skipped), 72h TTL, so at most 3 generations stay live. Its only PodVolumeBackup is `scanning/trivy-server-0` `data`; drill namespaces are transient.
- **Morning-check verdicts**: expect neither emptyDir PVBs nor `Skip pod volume` warnings from Succeeded/Completed pods (kopia-maintain, openobserve-sync, talos-backup Jobs). emptyDir PVBs mean the Schedule lost its `resourcePolicy`. `FailedValidation` means a malformed or missing `volume-policy` ConfigMap or an Unavailable BSL; read `kubectl -n backups get backups.velero.io <name> -o jsonpath='{.status.validationErrors}'`.
- **Ad-hoc backups without `--resource-policies-configmap volume-policy`** fs-back-up every emptyDir again, and ctrl-node pods error (no node-agent runs there).
- **Server logs**: the kubelet keeps only recent ones; older history is in O2 (`log_query`).

## RTO/RPO

- **RPO 24h**: both pipelines run daily (velero 03:00, talos-backup 04:00), so worst-case exposure is one cycle.
- **RTO, data-path restore**: 24s end-to-end (17s restore-only) for a 1Gi PVC under the volume policy, exec-verified byte-identical.
- **RTO, real-PVC restore with namespace mapping**: 70s restore-only (a 1.8 GB PVR moved in ~64s), ~104s end-to-end to exec-verified content in the clone pod.
- **RTO, cluster state**: ~15-20m on the etcd restore path (~6-7m to members rejoined, then ~10m of flux/HelmRelease conformance), against ~10m for a full terraform rebuild. A single-node loss auto-rejoins with no operator action.
- **RTO, OpenObserve rebuild**: ~1 min to serving, alert delivery blind ~3 min; history needs the file-list recovery ("OpenObserve data recovery").
- The cloud cluster re-derives its own targets ([cloud notes](../../manifests/clusters/cloud/notes.md)).

## Drill cadence

- **Etcd restore**: quarterly, and after any storage or etcd machine-config change ([etcd-backups.md](etcd-backups.md)). The live re-drill waits for an HA topology; that runbook carries the single-ctrl adaptation.
- **Velero data path**: after any storage change (the skill's drill, plus "Restores" below).
- **Object restore**: after any change to the object path. Volume-policy and kopia repo-state changes don't touch it.
- **BSL drill**: after changing a velero detector, the BSL, or the OpenObserve version.

## Kopia repo integrity check (read-only)

`Ready` BackupRepositories and green maintenance runs don't prove a repo is sound, and they don't show orphaned snapshots. Run this check monthly, after any velero bump or storage incident, and whenever `velero_backup_deletion_failed` fires. `kopia_verify` runs a throwaway kopia CLI container in `--readonly` mode against one repo (`<repo>` = the volume namespace, prefix `velero/kopia/<repo>/` in bucket `backups`); mechanics and gotchas: `kopia_verify --help`. Captures go under `.agents/temp/cache/kopia/out/`. Keep stderr apart from `--json` output, because kopia prints connect chatter on stderr.

```
kopia_verify --check                                                  # s3.cloud.test reachable from local-test-internal
O=.agents/temp/cache/kopia/out; mkdir -p $O
kubectl -n backups get podvolumebackups.velero.io -o json | jq -r '.items[] | [.metadata.labels["velero.io/backup-name"], .spec.pod.namespace, .spec.pod.name, .spec.volume, .status.phase, .status.snapshotID] | @tsv' | sort > $O/pvb-snapshots.tsv
for r in $(kubectl -n backups get backuprepositories.velero.io -o jsonpath='{.items[*].spec.volumeNamespace}'); do
  kopia_verify $r content verify  > $O/$r-content-verify.txt 2>&1    # verifyCounters: totalErrorCount / missingPacks
  kopia_verify $r snapshot verify > $O/$r-snapshot-verify.txt 2>&1   # metadata walk of every snapshot
  kopia_verify $r snapshot list --all --json > $O/$r-snapshots.json 2> $O/$r-snapshots.stderr
  jq -r '.[].id' $O/$r-snapshots.json | sort -u > $O/$r-kopia-ids.txt
  awk -F'\t' -v r=$r '$2==r {print $6}' $O/pvb-snapshots.tsv | sort -u > $O/$r-pvb-ids.txt
  echo "$r orphans=$(comm -23 $O/$r-kopia-ids.txt $O/$r-pvb-ids.txt | wc -l) missing=$(comm -13 $O/$r-kopia-ids.txt $O/$r-pvb-ids.txt | wc -l)"
done
kopia_verify scanning snapshot verify --verify-files-percent=100 <newest data-trivy-server-0 snapshot id>   # one snapshot only: it streams through the load haproxy
```

- **Damage** is a verify error (`totalErrorCount`/`missingPacks` > 0), or `missing` > 0 for a backup that isn't `Deleting`, and it means a repo reset. Snapshots missing for a backup mid-deletion were forgotten on purpose.
- **Orphans** are kopia snapshots no live PodVolumeBackup references: the silent no-op deletions of the stale-index defect. They aren't damage, but they leak storage; cleanup needs a kopia write step no procedure sanctions, so they persist until a repo reset.
- **`snapshot list` failing from a fresh process** with `unable to load manifest contents … BLOB not found` is damage, not the stale-index fingerprint.

## Stale kopia index on arm64

Deletions fail `BLOB not found` or silently orphan snapshots (velero-io/velero#10614).

- **Fingerprint**: expired backups stay `Deleting`, with DeleteBackupRequest `.status.errors` reading `error to delete manifest <id>: … unable to load manifest contents … failed to get blob with ID q…: BLOB not found`. A fresh `kopia_verify <ns> manifest show <id>` loads the manifest, or reports it cleanly `not found` (already forgotten), and `kopia_verify <ns> content verify` finds 0 missing packs. `velero_backup_deletion_failure_total` climbs about hourly (the gc controller re-creates the DBRs) and drops to 0 when the server restarts. Every BackupRepository stays `Ready` and maintenance succeeds. The missing `q` blob can change between hourly retries.
- **Cause**: velero 1.18.x passes kopia's `MaxListCacheDuration` in nanoseconds, so on arm64 the long-running server never re-lists the index blobs. Full maintenance legitimately rewrites short `q` packs and deletes them, and the server's frozen view keeps resolving manifests into the deleted packs. Deleting a snapshot written after the listing froze does nothing, while velero logs `Batch deleted snapshots […]` as success, so the snapshot is orphaned for good. rustfs loses nothing: a fresh kopia process sees a consistent repo.
- **Fix**: velero ≥1.19.0 (velero-io/velero#10637); 1.18.x is unfixed through v1.18.4. Policy on 1.18.x: accept and detect; no scheduled restart, no pre-release velero.
- **Orphaning is not deterministic**: a GC of 23 snapshots on a server up ~69h forgot all 23, so only a post-GC snapshot-ID check proves a forget. `velero_backup_deletion_failed` surfaces a recurrence; the integrity check is the only orphan signal.

**Remedy** (human-approved):

1. Outside 02:45–03:30Z, with no backup `InProgress` and no maintenance Job active: `kubectl -n backups rollout restart deployment/velero`.
2. Within minutes, before the next hourly maintenance compaction: `velero --kubeconfig cluster/local/.temp/kubeconfig --namespace backups backup delete <names> --confirm`. The restarted server's gc controller usually clears the expired `Deleting` backups itself within the first minute.
3. Prove the forget: the deleted backups' PVB snapshot IDs are absent from a fresh `kopia_verify <ns> snapshot list --all --json`.

## Resetting a kopia repo (destructive, human-approved)

Reset only for confirmed damage (the integrity check), or to give a dormant repo a clean baseline once nothing references it. A reset discards every restore point in the repo.

1. **Preconditions**: no live PodVolumeBackup references the repo (`kubectl -n backups get podvolumebackups.velero.io -o json | jq '[.items[] | select(.spec.pod.namespace=="<r>")] | length'` → 0), or delete those backups first with `velero backup delete --confirm`. Work in the quiet window: outside 02:45–03:30Z, no backup `InProgress`, no `*-maintain-job-*` active, no ad-hoc backups.
2. **Key list and approval**: `rustfs ls main/backups/velero/kopia/<r>/ --recursive | awk '{print $NF}' > <r>-keys.txt`. Keys print bucket-relative; check that every one starts with `velero/kopia/<r>/`. Count them by type (`p`/`q`/`x*`/`_log`/`kopia.*`/`udmrepo.Repository`); `rustfs du <prefix>` sizes it (recursive live listing; `--snapshot` errors rc=5 until the scanner has run since container start). Get explicit human approval for the exact key count.
3. **CR removal is human-run**: `kubectl -n backups delete backuprepositories.velero.io <r>-default-kopia` (the agent deny `kubectl * delete *backup*` covers it).
4. **Delete the objects**: dry-run one key (`rustfs object remove --dry-run main/backups/<first key>`), then `sed 's#^#main/backups/#' <r>-keys.txt | xargs -n 100 rustfs object remove --force`. Never `rc rm --recursive`: it removes nothing, and it's denied. The bucket is unversioned, so removals are final.
5. **Re-list twice, 60s apart**: both lists show 0 keys. The next backup writing to the namespace re-creates the BackupRepository and initializes an empty repo. Unverified: deleting an old backup whose repo was reset should no-op successfully, because kopia `manifest.Delete` returns nil for unknown IDs.

## Alerts

The detectors are `manifests/bases/observability-config/openobserve-sync/alerts/velero_*.json`, reconciled into O2 by the openobserve-sync Job; semantics and the edit path: [observability-config README](../../manifests/bases/observability-config/README.md) `## openobserve-sync alerts`. `period` / `frequency` / `silence` are in minutes.

- **`velero_backup_failed`** (60/30/240): `max by (schedule) (increase(velero_backup_failure_total[24h]) > 0 or increase(velero_backup_partial_failure_total[24h]) > 0 or increase(velero_backup_validation_failure_total[24h]) > 0)`. The partial-failure arm is required: a backup with failed PVBs lands `PartiallyFailed`, which velero counts only in the partial-failure counter. The validation arm catches `FailedValidation` (an Unavailable BSL, or a missing or invalid `volume-policy`; read `.status.validationErrors`). The inner `[24h]` is the memory: `period` 60 keeps an episode critical ~25h (1440 would keep it ~48h).
- **`velero_backup_stale`** (60/30/240): `(time() - max_over_time(velero_backup_last_successful_timestamp{schedule="pvcs"}[26h]) > 93600) or absent_over_time(velero_backup_last_successful_timestamp{schedule="pvcs"}[26h])`. It fires when no `pvcs` backup succeeded in 26h, or none ever did. The gauge is written only for a fully successful backup (never for PartiallyFailed); velero re-derives it from existing Completed backups on every resync and restart, so it drops only when no Completed backup of the schedule exists. The `absent_over_time` arm therefore covers never-succeeded, every-night-PartiallyFailed, and BSL-Unavailable states. `max_over_time` reads O2 history, so a sample gap doesn't blank it. The stream's `"now"` seed only makes the stream exist so the sync Job can create the detector. After a rebuild it fires until the first success; `velero backup create --from-schedule pvcs` clears it.
- **`velero_bsl_unavailable`** (10/5/60): `max by (backup_location_name) (velero_backup_location_status_gauge{backup_location_name="default"}) < 1` (1 = Available; the BSL controller revalidates every minute). Every backup then lands `FailedValidation`, and backup-sync and restores stop. Read `.status.message` ("BSL validation landmine").
- **`velero_repo_maintenance_failed`** (120/30/240): `increase(velero_repo_maintenance_failure_total[2h]) > 0`; an admission-blocked maintenance fleet shows here. `increase()` fires only on new deltas, never on historical nonzero counters. After the `backups` bucket's contents are wiped, maintenance Jobs fail `repository not initialized` until the next successful nightly re-initializes the repo; if it persists past the nightly, investigate the backup before assuming a wedged Job fleet.
- **`velero_backup_deletion_failed`** (120/30/240): `increase(velero_backup_deletion_failure_total[2h]) > 0`: expired backups stuck `Deleting`. Read the DBR `.status.errors`; `BLOB not found` = the stale-index defect. `increase()` absorbs the counter reset on a server restart. It can't see no-op orphan deletions (velero counts them as successes); the integrity check does.
- **O2 v1.1.2 evaluation**: `period` is a look-back (fires if the condition held at any step in the last `period` minutes). Evaluations align to `frequency`, and a new or recreated alert evaluates immediately. Silence stops evaluation, so a clear shows only at the first evaluation after the silence. A zero-row `<` gate "fires" without mail, so every absence check must return a series. Subjects always read `[critical]`, and the body is a label dump, not `row_template`.

| Detector | Computed fire | Measured fire | Computed clear | Observed clear |
|---|---|---|---|---|
| `velero_backup_failed` | ≤31m after the terminal phase | ~25m (PartiallyFailed nightly); 29m55s validation arm (a fire 6s after an aligned evaluation waits the full frequency); 18s at alert creation | last failure + 24h + 60m, at a post-silence evaluation (≈25–29h) | replay only: ok from failure + 25h at the next evaluation outside a silence |
| `velero_backup_stale` | absent arm: at creation without history, else 26h after the last sample + ≤30m; stale arm: last success + 26h + ≤30m | absent arm ~7s at creation (throwaway copy on a never-existing schedule); 26h onset not boundable | ≤ period after the next success, at the first post-silence evaluation (≤ ~4.5h) | computed only |
| `velero_bsl_unavailable` | ≤1m validation + ≤1m scrape + ≤5m = ≤7m | 3m17s after the BSL's `lastValidationTime` | ≤15m after Available, or at the post-silence evaluation (≤65m) | first post-silence evaluation, 60m after the fire mail; no second mail when the gauge read `1` for the whole 10-min look-back |
| `velero_repo_maintenance_failed` | ≤31m | computed only (no non-destructive trigger) | ≈4–4.5h | ≈4h |
| `velero_backup_deletion_failed` | ≤31m steady state | ≈0 (first evaluation at creation against a live failure) | ≈4–4.5h | ≈3h53m (after a server restart reset the counter) |
| `job_failed` (talos-backup; 1/5/60) | ksm scrape ≤60s + ≤5m = ≤6m | 2m52s (throwaway failed Job) | Job deletion + O2 look-back (~4–5m) + ≤5m, after silence (≤65m) | series gone 3m54s after the TTL deleted the Job; the level can stay critical on `scanning` rows from trivy Jobs, which age out in 10m |

## Data-mover hosting pods

Velero's temporary hosting pods hardcode `TerminationGracePeriodSeconds: 0` (v1.18.1 exposer builders: `pkg/exposer/pod_volume.go`, also `csi_snapshot.go`/`generic_restore.go`; no values knob). Any tgps-floor policy needs the velero PolicyException, which lists `require-graceful-termination` in its `policyRefs` and matches the hosting pods by the `velero.io/pod-volume-*` labels. **Regression fingerprint**: every PVB of a run `Failed` while the Backup reads `PartiallyFailed` (k8s objects still succeed); only the partial-failure arm alerts.

## Deleting backups

The resurrection trap and the forget proof: the skill. A backup deleted with `velero backup delete --confirm` before its TTL stays gone: the TTL expiry passes with no resurrection and no DBR errors. Any `kubectl delete` in namespace `backups` is agent-denied (the `kubectl * delete *backup*` pattern matches the namespace name), so one-off cleanup there (a BackupRepository CR, a pre-TTL talos-backup Job) is human-run.

Small objects-only test backup, then confirm it landed:

```
velero --kubeconfig cluster/local/.temp/kubeconfig --namespace backups backup create test-backup --include-namespaces storage --snapshot-volumes=false --default-volumes-to-fs-backup=false --ttl 1h
rustfs ls main/backups/velero --recursive
```

## BSL validation landmine

Velero's BSL validation (`IsValid`) scans the BSL root (`backups/velero/`) and rejects any directory velero doesn't own; the valid subdirs are `backups restores restic metadata plugins kopia`. `talos/` at the bucket root is harmless.

- **Schedule fires aren't skipped** (v1.18.1): each creates a Backup that lands `FailedValidation` ("backup can't be created because BackupStorageLocation default is in Unavailable status."), incrementing `velero_backup_validation_failure_total{schedule}` while `attempt_total` stays flat. An unavailable BSL also blocks backup-sync and restores, and it may fail a kopia maintenance run.
- **Signals**: `velero_bsl_unavailable` fires within minutes; `velero_backup_failed`'s validation arm fires ≤31m after the next schedule fire.
- **Fingerprint**: BSL `Unavailable` with `.status.message` containing `invalid top-level directories: [X]`, plus `FailedValidation` Backups.
- **Defense**: every bucket writer owns a distinct top-level prefix (talos-backup `S3_PREFIX: talos`, BSL `prefix: velero`), and nothing but velero writes under `velero/`.
- **Cleanup**: remove the foreign key per key with `rustfs object remove` (never `rc rm --recursive`), and delete the `FailedValidation` Backups with `velero backup delete --confirm`. They never upload, so backup-sync can't resurrect them.

## BSL drill

Proves `velero_bsl_unavailable` and the `velero_backup_failed` validation arm with measured latency (the Alerts table).

**Gates** (all must hold, else don't start). Run between 05:00Z and 21:00Z, never inside 02:15–04:45Z, and keep the window ≤ ~75 min. Run any mailpit-quiet-when-green check first: the drill leaves `velero_backup_failed` critical ~25h with `schedule: drill-231a` rows. `velero_backup_failed` must be quiet: any earlier failure has left its 24h window and the alert has passed its next post-silence evaluation. After an OpenObserve rebuild, the openobserve-sync Job must have re-created the Git detectors first (it stops at the first alert whose stream never appeared).

1. The newest `pvcs-*` backup is `Completed`: `kubectl -n backups get backups.velero.io -l velero.io/schedule-name=pvcs --sort-by=.metadata.creationTimestamp -o custom-columns=N:.metadata.name,P:.status.phase | tail -1`.
2. `velero_backup_failed` and `velero_bsl_unavailable` are at level `ok` (`prometheus_query -a`; O2 `GET /api/v2/default/alerts`, field `.list[].level`).
3. The BSL is `Available`: `kubectl -n backups get backupstoragelocations.velero.io default -o jsonpath='{.status.phase}'`.
4. No backup is `InProgress`/`New`, and no Job is active in `backups`.
5. `rustfs ls main/backups/velero/` lists only `velero/backups/` and `velero/kopia/`.

**Steps** (bounded; on any cap, or at 02:15Z, jump to cleanup). `V='velero --kubeconfig cluster/local/.temp/kubeconfig --namespace backups'`:

1. **Break the BSL**: record T0, run `rustfs object copy /etc/hostname main/backups/velero/drill-231/marker`, confirm with `rustfs ls main/backups/velero/drill-231/ --recursive`.
2. **BSL Unavailable, ≤3 min** (poll every 10s): record `.status.lastValidationTime` and `.status.message` (expect `invalid top-level directories: [drill-231]`), then wait ≤3 min for `prometheus_query -v 'velero_backup_location_status_gauge{backup_location_name="default"}'` to read `0`.
3. **Throwaway schedule**, created just after a `*/5` boundary and at least 4 min before the next, so the counter's `0` sample lands before the first fire: `$V schedule create drill-231a --schedule '*/5 * * * *' --skip-immediately=true --include-namespaces drill-231a-none --snapshot-volumes=false --default-volumes-to-fs-backup=false --ttl 1h0m0s`.
   - Wait ≤3 min for `velero_backup_validation_failure_total{schedule="drill-231a"}` to read `0` (`increase()` needs two samples).
   - Wait ≤7 min for a `FailedValidation` Backup labelled `velero.io/schedule-name=drill-231a`; record its creationTimestamp T_fire and `.status.validationErrors`. Fires land ~40s after the cron boundary.
   - Wait ≤3 min for the counter to read `1`, then `$V schedule pause drill-231a`.
4. **BSL mail, ≤15 min after the validation time**: `mailpit -q velero_bsl_unavailable` (searches all messages; `<created>` gives the latency), then `mailpit -b <id>`. Record the latency and the row `backup_location_name: default | value: 0`.
5. **Validation-arm mail, ≤62 min after T_fire**: `mailpit -q velero_backup_failed`, then `-b <id>`; record the latency and the row `schedule: drill-231a`.
   - **Late-mail guard**: if it hasn't arrived by the BSL mail + 40 min, run the marker half of step 6 now (remove the marker, re-list twice, BSL `Available`, gauge `1`) and keep waiting up to the cap. The BSL detector's first post-silence evaluation (BSL mail + 60 min) looks back 10 min, so a gauge still `0` then sends a second BSL mail. Keep the paused schedule and its backups until the mail lands: `schedule delete` drops the `drill-231a` counter series (velero's `metrics.RemoveSchedule`), and the stored increment fires regardless of the BSL state.
6. **Cleanup (always)**:
   - `rustfs object remove main/backups/velero/drill-231/marker`; `rustfs ls main/backups/velero/ --recursive | grep -c drill-231` → 0, again after 60s.
   - The BSL is `Available` and the gauge reads `1`, each within 3 min.
   - `$V backup delete <each drill-231a backup> --confirm`, then `$V schedule delete drill-231a --confirm`.
   - After 3 min (the backup-sync window): no `drill-231a` backups, the schedule is NotFound, and `rustfs ls main/backups/velero/backups/ --recursive | grep -c drill-231a` → 0.
7. **Clear**: at the BSL mail + 70 min, `velero_bsl_unavailable` is `ok` with no second BSL mail. `velero_backup_failed` then stays critical ~25h on `schedule: drill-231a` rows; attribute it to the drill.

**Acceptance record** (in the tracking issue; latencies into the Alerts table): T0, BSL `lastValidationTime` and message, gauge-0 time, T_fire with its validationErrors, BSL mail id/time/latency, validation-arm mail id/time/latency with its row, cleanup time with the checks above, the BSL clear-observed time, and any `velero_repo_maintenance_failed` mail in the window as an opportunistic latency sample.

**Measured run**, offsets from T0: BSL `Unavailable` +6s, gauge `0` +1m53s, BSL mail +3m23s, counter `0` +3m59s, fire +8m39s, validation-arm mail +38m34s, cleanup done +44m12s, BSL clear +63m23s (44m total window, guard unused, no second BSL mail).

## Restores

Every `velero` command here takes `--kubeconfig cluster/local/.temp/kubeconfig --namespace backups` (`$V` above; the skill's CLI quirks).

**Object restore with namespace mapping**: clones can't fight flux, and HelmRelease CRs plus helm release secrets come back into the clone for review.

```
$V backup create phase1-object-drill --include-namespaces cert-manager --snapshot-volumes=false --default-volumes-to-fs-backup=false --ttl 1h
$V restore create phase1-restore --from-backup phase1-object-drill --namespace-mappings cert-manager:cert-manager-drill
```

Expect `0 errors` and ~19 benign `No annotations found ... using restore spec setting: false` warnings. Deployments, secrets, configmaps, SAs, and CRs restore (the ClusterIssuer comes back `True`). Delete the drill namespace when done.

**Data restore needs `local` PVs**: velero FSB silently skips hostPath volumes, because node-agent reaches only data staged under `/var/lib/kubelet/pods/<uid>/` (the check in `pkg/podvolume/backupper.go` is `pv.Spec.HostPath != nil`, no opt-in). The wiring:

1. `storage-config/*.storage-class.yaml`: the `defaultVolumeType: local` annotation on both StorageClasses.
2. `clusters/local/backups/velero-values.yaml`: `nodeAgent.extraArgs: [--node-agent-configmap=node-agent-config]`.
3. `backups/node-agent-config.config-map.yaml`: `podResources` for the data-mover hosting pods (BestEffort by default, which `require-resource-limits` denies).
4. `policies-config/allow-velero-security-contexts.policy-exception.yaml`: matches the hosting pods by the `velero.io/pod-volume-backup`/`velero.io/pod-volume-restore` labels.

- **The annotation affects new PVs only.** A rebuild provisions every PV as `local`. On a cluster with older hostPath PVs, leave them until a rebuild; never recreate a stateful workload's PVCs out-of-band to convert them, because the volume may hold the only copy of its data.
- **Data-path drill backups pass the policy**: `$V backup create data-drill-1d --include-namespaces drill-1d-data --resource-policies-configmap volume-policy --snapshot-volumes=false --ttl 6h` exercises exactly the nightly's path; a plain ad-hoc backup creates zero PVBs. The throwaway pod must pass admission: pinned tag, runAsNonRoot 65534, seccomp, caps dropped, requests/limits. A PVB `Failed` with an admission-webhook message means the PolicyException or `podResources` regressed. Benign restore warnings: `already exists` rows and the VolumeGroupSnapshotContent stub-list warning.
- **Real-PVC restore with mapping**: `$V restore create scanning-drill-1d --from-backup <backup> --namespace-mappings scanning:scanning-drill` moved the PVB's full 1,816,543,385 B in ~64s, and the `scanning` repo stayed clean (`content verify`: 0 errors, 0 missing packs).
- **A live app rewrites its caches on startup**: in the clone, `trivy.db` and `metadata.json` were byte-identical, but `fanal.db` was same-size and rewritten by the clone's own startup seconds after the PVR finished. Compare mtime with the PVR `completionTimestamp` before calling a delta a kopia read defect. Velero also writes a 0-byte `.velero/<uuid>` marker.
- **A new namespace gets a new kopia repo**: a drill's PVB lands in a new BackupRepository (`<ns>-default-kopia`, prefix `velero/kopia/<ns>/`) whose hourly maintenance runs forever. Cleanup is mandatory: `velero backup delete --confirm`, prove the forget (`kopia_verify <ns> snapshot list --all --json` → 0), have a human delete the BackupRepository CR, then remove leftover keys per key with `rustfs object remove`.
- **Restores sit outside the stale-index blast radius, with one residual**: PVR data movers run in fresh hosting pods with an empty per-pod kopia cache (a fresh index view at `Open()`). A full maintenance compaction completing mid-restore can still fail a fresh client's blob load (`BLOB not found` from the data path). Run restores with no `*-maintain-job-*` active in `backups` and keep them minutes-scale. On `BLOB not found` in the PVR hosting pod: capture its name and logs, wait for maintenance to finish, and retry once; a repeat failure contradicts the fresh-process evidence, so STOP and escalate before any repo action.

## OpenObserve data recovery

OpenObserve is excluded from the nightly by the volume policy: its recovery is a rebuild, not a velero restore. Three places hold its data:

- **The 5Gi PVC `observability/data-openobserve-0`**: SQLite metadata (including the `file_list`, the query-time index of every S3 parquet file) and the ingester WAL (256MiB pre-allocated per partition; WAL scales with partition count, not data: 1.35GiB across 122 files against 13MiB of SQLite). The query cache and compaction staging live on a separate 2Gi emptyDir (`ZO_DATA_CACHE_DIR=/var/lib/openobserve-cache`). The data archive is not on the PVC (19,997,169 `k8s_logs` rows over 10d far exceed 5Gi), but the index that makes it queryable is, and a fresh instance never rebuilds it by itself.
- **rustfs bucket `openobserve`** (`ZO_S3_BUCKET_NAME`): the history, `files/_meta/` plus `files/default/{index,logs,metrics,mindex}/` parquet and indices. List one level at a time; a recursive listing of `files/default/` times out on key count.
- **Git**: alerts, dashboards, and destinations are `observability-config` files, re-created by the openobserve-sync Job (Git is the source of truth), which re-runs only on a ConfigMap-hash change plus its `kustomize.toolkit.fluxcd.io/force: Enabled` trigger.

**Procedure** (steps 1–2 are human; dashboards, query history, and alert delivery go blind for the window):

1. **(HUMAN DECIDE)** Pick the window: never inside 02:15–04:45Z, never during another drill. An alert firing mid-rebuild is delayed until O2 is back.
2. **(HUMAN-RUN)** Delete the PVC `observability/data-openobserve-0` (it goes `Terminating` on the pod-protection finalizer), then the `openobserve-0` pod; the StatefulSet recreates the pod with a fresh PVC (new PV name) in ~3 min. Never force, never live-patch.
3. **Watch recovery**: the fresh pod starts with empty SQLite, re-registers streams from live ingestion, and serves fresh data within ~1 min of starting (`prometheus_query 'up'` returns). History is not queryable until step 4: v1.2.0 is the same: a fresh instance never loads the file list from storage at startup (verified: `count(*) WHERE _timestamp < W` → 0 on the fresh pod before any insert).
4. **Recover the file list in-pod** (distroless image: binary `/openobserve`, `-a ""` = the default storage account, no writable path beyond `/tmp`):
   ```
   kubectl -n observability exec openobserve-0 -- /openobserve recover-file-list -a "" -p files/default/file_list/ -i    # dump prefix: pointer rows only
   kubectl -n observability exec openobserve-0 -- /openobserve recover-file-list -a "" -p files/default/logs/k8s_logs/ -i  # without -i: dry-run INSERTs
   ```
   Repeat per stream: `logs/{k8s_audit,k8s_events,triggers,default}/`, then `metrics/`.
   - **The per-stream raw re-list is the working recovery**: ~12s for all five `logs/` prefixes (~3,500 files), ~15 min to LIST `metrics/` (~1.3M files) plus ~43 min to INSERT it (measured 2,588s for 1,283,992 files, ~494 files/s). It restores pre-rebuild `k8s_logs` rows and pre-rebuild PromQL series (drill-verified: hourly DISTINCT-row counts continuous right up to the wipe point).
   - **The dump prefix is a partial tool**: inserted dump entries serve only MERGED dump parquets (the compactor's Filelist merge stamps the KV min/max the union predicate needs; a v1.2.0 drill served ~2.2M pre-rebuild `k8s_logs` rows this way). RAW hourly dump parquets lack the KV footer, so their pointer rows are dead 0/0 entries (`min_ts or max_ts is 0` WARNs) — and the merge lags ~8h behind the dump writer, so the newest dumped hours recover as dead pointers. Metric streams may have no dumps at all. Run the per-stream raw re-lists regardless; the dump insert is only a head start on old logs windows, and an upstream bug (raw-dump recovery dead-ends unmerged dumps) owns the tail hole.
   - **Retry classes during recovery**: a LIST 403 with a bare-text `Forbidden` body is the load LB's reject path, not rustfs (rare since the inspect-delay fix; rustfs IAM answers XML `AccessDenied`); a HEAD 404 on a same-day file is O2 compaction TOCTOU. Either aborts a `recover-file-list` run mid-prefix; a partial insert is inert (search dedups by file key), so one re-run of a FAILED prefix is the whole remedy — a prefix that exited 0 is never re-run (duplicate work, not correctness).
   - **`index/` and `mindex/` re-lists are waived**: corrupt O2 `PFA1`-container `.ttv` files block both, and `str_match` full-text and PromQL work on a fresh pod with no index entries. Revisit only if a query shape needs them.
   - **Duplicate inserts are inert** (search dedups by file key) — the never-re-run rule guards against wasted duplicate work, not correctness: re-running an exit-0 prefix re-ships rows for nothing; re-running a failed/partial prefix is safe and expected.
   - **Skip `reset -c file-list-jobs`**: it re-queues compaction to push history into the dump path, which is a partial tool (merged dumps only, newest hours dead, metrics often undumped) — the per-stream raw re-list is the working recovery, and a reset can't fix either dump-path defect.
   - **`gc-file-list`** deletes past-retention date dirs on remote storage: an orphan cleanup tool, never a repair tool.
5. **Force the re-seed (HUMAN-RUN)**: delete the completed sync Job; flux re-creates it on the next `observability-config` reconcile (a bare reconcile doesn't, since the hash is unchanged). Dashboards come back with new ids. An alert whose source stream is still missing fails the Job (`Stream <name> not found` through the retries, backoff `failed=2`); add the stream to the lazily-materialized seed file ([observability-config README](../../manifests/bases/observability-config/README.md) `## openobserve-sync streams`).
6. **Verify**: `GET /api/v2/default/alerts` lists the Git-owned detectors (levels reset), the dashboard list shows the Git-owned dashboards, and a test mail arrives if delivery is drilled.

**RPO**: fresh pod serving in ~1 min after the PVC delete; ~2 min end-to-end to full queryable logs history and ~45 min to full metrics history (listing ~15 min + insert ~43 min at ~1.3M files); alerting re-seeded inside the same window; alert delivery blind ~3 min.
