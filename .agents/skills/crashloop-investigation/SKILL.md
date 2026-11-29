---
name: crashloop-investigation
description: CrashLoopBackOff, OOMKilled, or silent exits — find the killer (OOM, error, tetragon, admission), limit vs leak via audits and trends, size per convention, verify a failure cycle. Runs in a subagent; the root agent dispatches it, never loads it.
---

# CrashLoopBackOff investigation

Detail: [runbooks/local/crashloop-investigation.md](../../../runbooks/local/crashloop-investigation.md).

## 1. What killed the container?

Start with `pod_status [-n ns]`: phase, restarts, and last exit code/reason per container.

- **OOMKilled / exit 137**: memory limit (step 3). A silent exit with empty logs is almost always an OOMKill: SIGKILL lands before the process can log.
- **137 that isn't OOM**: a tetragon deny-list kill is also SIGKILL. Tells: death in the same second as start, empty previous logs (a JVM/heap death takes seconds and usually logs), and pod labels matching an `exec-deny-list-*` podSelector. Confirm in the events stream (`kubectl -n security logs -l app.kubernetes.io/name=tetragon --all-containers`; the exec'd binary shows in `process_exec`). The fix is scoping the workload out of the policy, not sizing (example: strimzi's `env→bash→script` entrypoint hit the interpreter kill list).
- **Error / exit 1**: read the previous container's logs: `kubectl -n <ns> logs <pod> --previous --tail=50`.
- **Never starts**: look for `admission webhook ... denied the request: Policy <name> failed` in events (step 2).

## 2. Kyverno or workload?

`policy_report` summarizes admission verdicts (failures > 0 = denials in play). A denied pod's template violates a policy (requests/limits, `runAsNonRoot`, seccomp, capabilities, `:latest`): fix the workload if it's ours. A controller/operator generating non-compliant pods with no config knob gets a scoped PolicyException in `policies-config/*.policy-exception.yaml` (namespace + name-prefix matching, rationale in the group README per the `writing-yaml` Comments rules). For resource-less exempt containers (e.g. an operator's config-reloader sidecar), a LimitRange can be the better fix.

## 3. Memory: limit too low, or a leak?

```
memory_audit 50                                                  # usage vs limits, cluster-wide
prometheus_query 'max_over_time(k8s_pod_memory_working_set{k8s_namespace_name="<ns>"}[6h])'   # O2 kubeletstats family
```

- **Judge the trend, not a snapshot.** A below-limit snapshot doesn't clear a limit: bursts kill between snapshots (a volume server died at its 240Mi limit with `kubectl top` at 183Mi). Judge headroom against the range-query peak.
- **Metrics store (openobserve)**: check cardinality too. O2 rejects name-less selectors (`{__name__=~".+"}` → `metric name is required`), so count per metric: `prometheus_query -c 'count by (service_name) (<metric>)'`. Memory growth usually tracks series growth.
- The `pod_oom_killed` alert catches ceiling hits invisible in logs; mail lands at http://mail.cloud.test (`mailpit`).

## 4. Fix and verify

Size per the convention (request ≈ P99 × 1.2, limit = 1.5 × request; the `resource-sizing` skill). Deviations record their rationale in the group README component's `### Sizing`; velero's request covers the observed kopia burst while its 512Mi limit absorbs spikes. Bump, reconcile from the root, then confirm stability across at least one full failure cycle: velero's cycle was ~14 min, so a few minutes of uptime proves nothing.

**Worked example**: velero had 20 restarts, OOMKilled exit 137, logs ending silently after `Start to prepare repo` (kopia). 88Mi/132Mi → 256Mi/512Mi; verified by `Prepare repo complete` and zero restarts past one full cycle.
