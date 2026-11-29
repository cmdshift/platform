---
name: cilium-test
description: Full-cluster Cilium connectivity test via cilium_test, with temp admission scaffolding (kyverno PolicyException, privileged PSS labels, allow-all CNPs) applied and removed automatically. Validates networking and datapath connectivity. Runs in a subagent; the root agent dispatches it, never loads it.
---

# Cilium connectivity test

Manual procedure: [runbooks/local/cilium-connectivity-test.md](../../../runbooks/local/cilium-connectivity-test.md).

## Run it

```
cilium_test          # ~5 min with the default suite filter; extra args pass to `cilium connectivity test`
```

`tools/bin/cilium_test` applies temporary scaffolding, runs the test with a background loop that scaffolds namespaces as they appear (the ccnp suites create `cilium-test-ccnp*` mid-run), and removes everything on exit.

## Why scaffolding (three layers)

Fresh `cilium-test*` namespaces hit three admission/policy layers. The fixes are imperative and temporary on purpose; nothing goes into `manifests/`.

1. **kyverno** (Deny mode): test pods lack requests/limits/seccomp/`runAsNonRoot`, and the `host-netns` DaemonSet is hostNetwork. Signature: creation denied.
2. **PodSecurity**: unlabeled namespaces enforce `baseline`; test pods add `NET_RAW`, so namespaces need the `privileged` label. Signature: `FailedCreate` PSS violations.
3. **Cilium egress default-deny CCNP**: every namespace needs an allow-all CNP. Signature: hubble `Policy denied DROPPED` on client→echo flows.

## Wrapper defaults

- **`--flow-validation=disabled`**: monitor aggregation hides DNS flows, so the `DNS request ... not found` / `SYN ... dst=<service-ip> not found` spam is the matcher failing, not the datapath (cilium KPR=true sees service IPs itself).
- **Connectivity suites only**: policy suites (`deny-all`, `*-l7`, `to-fqdns`, ...) bring deny policies that union with the allow-all scaffold and can only fail here. Pass `--test ...` to run others.
- **`check-log-errors` excluded**: its only match is benign on talos-in-docker (missing `CONFIG_INET_DIAG_DESTROY`).

## Traps

- **The temp PolicyException is CEL-era** (`policies.kyverno.io`, `namespace: policies`): apply it with `kubectl apply`, never `kubectl -n kyverno apply`, or the namespace mismatch kills the run before any test.
- **policyRefs track the live VPolicies**: the echo deployments set `hostPort`, so `disallow-host-ports` must be listed; a dropped ref shows as admission-denied deployments mid-run.
- **A failed run leaves artifacts**: the next run fails with `serviceaccounts "echo-same-node" already exists`. Clean up first.
- **`--namespace-labels` misses the mid-run `cilium-test-ccnp*` namespaces**; the loop is the reliable mechanism.
- **Pods unready**: check admission events, then hubble:
  ```
  kubectl -n cilium-test-1 get events --sort-by=.lastTimestamp | tail
  kubectl -n kube-system port-forward svc/hubble-relay 4245:80 &
  hubble observe --namespace cilium-test-1 --verdict DROPPED
  ```
- **`Warning: would violate PodSecurity "restricted:latest"`** lines are warn/audit noise, not a block.
