---
name: observability
description: Read metrics, logs, and exec evidence, or confirm alerts fired — prometheus_query (PromQL, alert states), log_query (O2 SQL), exec_inventory, mailpit, tetra. Runs in a subagent; the root agent dispatches it, never loads it.
---

# Observability queries

OpenObserve (O2, svc/openobserve:5080, org `default`) is the single metrics and log store. `prometheus_query` and `log_query` each keep a shared port-forward (`--stop` evicts it) that `metrics_summary` and `exec_inventory` reuse. Flags, exit codes, and gotchas: `<tool> --help` (index: [tools/bin/README.md](../../../tools/bin/README.md)).

## prometheus_query

```
prometheus_query '<promql>'              # raw JSON; -v values only; -c one line per series
prometheus_query -c -r 6h '<promql>'     # range over m|h|d, ~30 points
prometheus_query -c --start "$t0" --end "$t1" --step 60 '<promql>'   # epoch s; --step overrides -r
prometheus_query -a [name]               # O2 alert state, read-only; exit 1 = no such alert
```

- **Alert state**: `-a` `level` (ok/critical) + `level_since` say whether it cleared or has evaluated yet; mailpit shows only what fired.
- **Labels**: `job` → `service_name`, `instance` → `service_instance_id`/`server_address`; metric-defined labels (`pod`, `namespace`, `container`) survive. Group by `service_name`.
- **Gaps in `-r` output are environment outages**, not query bugs: check `pmset -g log` (host sleep), then `docker ps` (companion uptimes), then the store.
- **Families**: `container_cpu_cfs_throttled_periods_total`; `k8s_pod_memory_working_set` (labels `k8s_namespace_name`/`k8s_pod_name`); `container_memory_working_set` (per container, adds `k8s_container_name`; no cadvisor `container_memory_*` exists); `kube_pod_container_status_restarts_total`; `up` (per `service_name`: `metrics_summary`).

## log_query

```
log_query -m "SELECT * FROM \"k8s_logs\" WHERE k8s_container_name = 'kyverno' AND body LIKE '%error%'" 1h
```

- **Streams**: `k8s_logs` (container logs), `k8s_audit`, `k8s_events`. SQL runs server-side, so `GROUP BY` aggregations (no LogQL) never hit a client cap, even over 24h.
- **Output**: default prints each hit's `body`; `-j` full hit JSON; `-m` prefixes `ns/pod/container` and needs those columns in the SELECT.
- **JSON paths**: fields live inside `body`: `CAST(body->'a'->'b' AS VARCHAR)`. `body['x']` fails; no `json_extract`/`json_value`. Full text: `str_match(body, 'x')`.
- **Truncation**: O2's `total` equals the cap when it binds; `log_query` prints `TRUNCATED` on stderr. Never conclude "no events" from truncated output.
- **O2 logs its own query plans into `k8s_logs`**, so text search matches your own query. Filter by `k8s_container_name`.
- **Tetragon event columns are the exporter's** (`security`, `tetragon-*`, container `export-stdout`); workload identity (ns, pod, binary, policy) is inside the JSON: extract from `body`, never filter on the workload namespace.
- **`k8s_audit`** (apiserver audit, agent `filelog/audit`) has no `body` or `k8s_*` columns: select `body_*` columns explicitly (`body_verb`, `body_objectref_resource`/`_name`, `body_user_username`, `body_responsestatus_code`, `body_requesturi`). Secret payloads are stripped at the collector: user, verb, objectRef, status only.
  ```
  log_query "SELECT body_verb, body_user_username, body_objectref_name FROM k8s_audit WHERE body_objectref_resource = 'persistentvolumeclaims' AND body_verb IN ('delete','deletecollection')" 24h
  # secrets: resource 'secrets', verbs create/update/patch/delete; exec: body_requesturi LIKE '%/exec%'
  ```
- **`k8s_events`** (gateway `k8sobjects` watch, no backfill): `body_object_reason`, `body_object_type`, flat `k8s_namespace_name`; `severity` = raw `Normal`/`Warning`. The `Kubernetes / Events` dashboard uses these.

## exec_inventory

```
exec_inventory 24h    # count, ns, binary, first/last seen (UTC), TOTAL
```

Server-side GROUP BY over tetragon `process_exec` events (enforcement kprobes excluded): the evidence base for deny-list widening.

- **Exit 1 = result hit the size cap**; never conclude from truncated data.
- **Init-exec gap**: entrypoint execs escape pod-scoped hooks, so an empty result never proves a binary never runs at container start (kyverno owns that half).

## mailpit

```
mailpit [limit]                  # "<id>  <subject>", newest first
mailpit -q <substring> [limit]   # "<created> <id> <subject>" across ALL messages
mailpit -s <substring>           # newest match: id + body
mailpit -b <id>                  # body, CR stripped
```

Exit 0/1/2/3 = found / no match / usage / unreachable.

- **Path**: O2 alerts → O2 SMTP → http://mail.cloud.test. The `openobserve-sync` Job syncs `observability-config/openobserve-sync/alerts/`, including the always-firing `watchdog`: its silence means broken delivery.
- Mail confirms a detector fired (`pod_oom_killed` included); `prometheus_query -a` gives its state. Rendered annotations (dashboard links) need the body: `-s`, then `-b`.

## tetra (Tetragon events)

```sh
kubectl -n security port-forward ds/tetragon 54321:54321 &   # gRPC is node-loopback only
tetra --server-address localhost:54321 getevents -o compact --namespace <ns>   # streams; no --number
tetra --server-address localhost:54321 tracingpolicy list    # also: status
```

- **CLI**: `getevents`, not `events`; `--server-address` precedes it; no `--policy` flag in 1.7 (grep instead).
- **bprm_check kills (exec deny-lists) are pod-less**: compact shows them as runc noise (`❓ syscall <node> /usr/bin/runc security_bprm_check`) and the exporter drops them (namespace ""). Use `-o json`, grep `process_kprobe.policy_name`; alerts use `tetragon_policy_events_total` ([security README](../../../manifests/bases/security/README.md)).
- **Stdout sink**: `kubectl -n security logs ds/tetragon -c export-stdout` has full k8s metadata minus kube-system/host events (gRPC is unfiltered) and feeds `k8s_logs`. Policies without a `podSelector` never reach it.
