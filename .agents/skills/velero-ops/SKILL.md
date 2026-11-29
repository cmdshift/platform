---
name: velero-ops
description: Velero backup and restore — nightly check (per-PVC PodVolumeBackups), kopia repo health, test backups, the kubectl-delete resurrection trap, restore drills, BSL-prefix trap, RTO/RPO, velero_wait. Runs in a subagent; the root agent dispatches it, never loads it.
---

# Velero backup operations

Detail: [runbooks/local/velero-backups.md](../../../runbooks/local/velero-backups.md); etcd snapshots: [runbooks/local/etcd-backups.md](../../../runbooks/local/etcd-backups.md).

## Architecture

BSL `default` → rustfs bucket `backups`, prefix `velero/`, at `s3.cloud.test` (user `backups-user`, secrets-server payload `backups/velero-s3-credentials`; egress via the backups CNP's `toFQDNs` rule). Schedule `pvcs`: 03:00 daily, all namespaces, `volume-policy` CM, 72h TTL (at most 3 generations). talos-backup owns prefix `talos/` in the same bucket (prefix rule: `backups/README.md`).

## RTO/RPO

- **RPO 24h** (daily pipelines).
- **RTO**: data-path restore 24s; 1.8GB real-PVC ~104s; etcd path ~15-20m vs ~10m rebuild.
- Any full-cluster restore needs the etcd runbook's post-restore checklist (controller crashloops, cilium VIP, kubelet wedge).
- **Cadence**: quarterly and after storage changes; the etcd re-drill is due and deferred until an HA homelab.

## Morning check

```
kubectl -n backups get backups.velero.io
kubectl -n backups get podvolumebackups -l velero.io/backup-name=<name>
```

Expect `pvcs-YYYYMMDD030015`-style `Completed` entries and one PVB per policy-fs-backed PVC (now `scanning/trivy-server-0 data`). emptyDir PVBs = the policy ref is lost; no PVBs = the data path broke (hostPath regression, or the PolicyException / `node-agent-config` CM dropped).

**If `Failed`**: describe the backup (`tail -40`), grep velero logs for errors, check restarts with `pod_status -n backups velero` (the server needs 256Mi+ for kopia repo prep), confirm BSL `Available` and the bucket (`rustfs ls main/`).

## Repo-maintenance health

All BackupRepositories `Failed` plus Warning events every ~5m = kopia maintenance Jobs blocked at kyverno admission (hardening: `velero-values.yaml`; mechanics: `backups/README.md`).

- **`status.recentMaintenance[0]` is the NEWEST entry**: read the last entry or `lastMaintenanceTime`, else a fixed repo reads `Failed`.
- Blocked-job Warning events land in `default` and linger ~1h after a fix; let them age out.
- **The image's uid** needs `docker create` + `docker export` (no shell, so `kubectl exec id` fails). `runAsUser` is numeric; re-resolve on any velero base/user bump.
- **Ready repos can be stale or orphaning on arm64** (velero-io/velero#10614): DBR `BLOB not found` while a fresh `kopia_verify … manifest show` loads = stale server index, not damage. Remedy (restart, then delete within minutes) and the `kopia_verify` integrity check: the runbook.

## BSL unavailable = FailedValidation

A foreign dir under `velero/` makes the BSL `Unavailable`; every backup then lands `FailedValidation` (the validation counter rises, not attempts). `velero_bsl_unavailable` fires in ~3m; fingerprint and drill: the runbook.

## Deleting: the resurrection trap

**Delete with `velero backup delete <name> --confirm`, never `kubectl delete backup`**: kubectl removes only the CR, and backup-sync re-creates it from the S3 objects within minutes. Then verify the objects are gone from `main/backups` and prove the kopia forget: the PVB snapshot IDs are absent from `kopia_verify <ns> snapshot list --all --json`. Any `kubectl delete` in `backups` (repo-reset CR, one-off Job) is human-run; `kubectl * delete *backup*` is denied.

## Restores

- **Object restore with mapping** (`--namespace-mappings <ns>:<clone>`): `0 errors` plus benign warnings; clone controllers crash-loop on leader election against the originals (expected).
- **Data restore**: FSB silently skips hostPath PVs; the StorageClasses carry `defaultVolumeType: local`, so new PVCs get `local` PVs. Node-agent Error-looping at startup = missing `node-agent-config` CM (ships with the release).
- **Drill after any storage change**: throwaway pod writes a marker to a local-path PVC → backup with `--default-volumes-to-fs-backup` → confirm a PVB → delete pod and PVC → restore → verify the exec-written file (`marker.txt` is the startup's own; only the exec file proves the path).
- O2 PVC loss is a rebuild, not a restore: runbook "OpenObserve data recovery".

## Alerts

Five velero detectors plus `job_failed` live in `observability-config/openobserve-sync/alerts/`; the openobserve-sync Job creates them in O2 create-only by name, so an edit needs an O2-API delete before the resync. `velero_backup_stale` has an `absent_over_time` arm. Shapes, O2 evaluation semantics (`period` = look-back, silence stops evaluation, zero-row `<` gates never mail), and fire/clear latencies: the runbook Alerts table. State: `prometheus_query -a [name]`; mails: `mailpit -q <detector>` (searches all messages).

## CLI quirks

- **Pass flags explicitly**; `KUBECONFIG` alone is not picked up: `velero --kubeconfig cluster/local/.temp/kubeconfig --namespace backups backup ...` (the install namespace is `backups`).
- **Ad-hoc backups create no PVBs** unless `--default-volumes-to-fs-backup` is passed (the Schedule sets it; ad-hoc defaults false), so a clean test backup proves nothing about the data mover.
- **Volume policy outranks pod annotations and is not inherited by ad-hoc backups**: pass `--resource-policies-configmap volume-policy` or `--from-schedule pvcs`. A malformed policy = `FailedValidation`.
- **No jsonpath output** (`-o` is table|json|yaml): poll with `velero_wait backup|restore <name>` (stops on any terminal phase). Backups finish in under a minute here; cap polls at ~2-3m.
- **kubectl spelling**: `backups.velero.io` (bare `backup` resolves to the CNPG CRD). Server logs: `logs -l name=velero`, not `deploy/velero` (may pick a node-agent pod).
