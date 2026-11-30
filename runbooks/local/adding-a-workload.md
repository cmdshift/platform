# Adding a workload

The checklist for deploying anything new to this cluster. All kyverno ValidatingPolicies run in **Deny** mode — everything below is enforced at admission, not advisory.

## 1. Sizing (kyverno-checked, convention-checked)

All containers + initContainers need cpu/memory requests and limits. Size per the convention (AGENTS.md → Do list): lean requests, generous CPU limits for bursts, memory = evidence not vibes. If unsure of usage, size conservatively and revisit with the audits (`memory_audit` / `cpu_audit` / `request_audit` — procedure in [memory-sizing-audit.md](memory-sizing-audit.md)).

## 2. Security context and shutdown

- pinned image tag — **never** `:latest` or floating (`main`)
- `runAsNonRoot: true` (pod or container level)
- `seccompProfile: RuntimeDefault`
- capabilities dropped `ALL`

Graceful shutdown: `require-graceful-termination` (Deny mode) rejects pods whose `terminationGracePeriodSeconds` is set below 5 — unset passes (the kubelet's 30s default counts as compliant). Worked example of the rejection: `kubectl run x --overrides '{"spec":{"terminationGracePeriodSeconds":0,...}}'` → `Policy require-graceful-termination failed`.

Conventions:

- For anything serving traffic, **set tgps deliberately**: ≈ max in-flight request duration + shutdown overhead. Don't drift on the 30s default for apps that need longer — pick an evidence-shaped value.
- **`preStop` hooks are convention, not policy.** Kyverno can validate presence only, never hook *effectiveness* — a presence-only Deny rule invites hooks that exist but do nothing. Add `preStop: sleep <grace-readiness-lag>` only when the app has no in-pod graceful drain of its own; when it handles SIGTERM properly, no hook is the better shape.
- The 1s-terminating system agents (cilium, cilium-envoy, hubble-relay, tetragon) are PolicyExcepted in `policies-config/` — deliberate, don't copy their values.

## 3. Helm hook jobs (if using a chart)

Render and size them — they're admission-checked too:

```
helm template <chart> | yq 'select(.kind == "Job")'
```

Known-proofed: cert-manager `startupapicheck.resources` (all-lowercase key!), velero `upgradeJobResources`. The no-knob case: a hook Job that renders zero resources with no values knob — fix with HelmRelease postRenderers SMP on its container (a past operator's pre-upgrade `cleanup` Job needed this). Full admission-policy context: [manifests/bases/policies/README.md](../../manifests/bases/policies/README.md).

## 4. Network policy

The cluster runs default-deny egress (except kube-system); every workload needs a CiliumNetworkPolicy in `bases/networking-config/`. House patterns (copy the closest match):

- `kube-apiserver` egress (almost everything)
- intra-namespace for peer traffic
- specific service: `toEndpoints` + `matchLabels: io.kubernetes.pod.namespace: <ns>` + port
- external companions: `toFQDNs: matchName: ${VAR_FQDN}` + port — the hostname is a `${VAR}` token in the base, with the value in the networking-config Kustomization CR's `postBuild.substitute` (e.g. the backups CNP's `${S3_FQDN}:80` rule; convention: `## ${VAR} tokens` in [manifests/README.md](../../manifests/README.md))
- ports named in rules are the **post-DNAT `targetPort`**, not the Service port (Service 80 → targetPort 8081): cilium enforces after service translation ([networking-config README](../../manifests/bases/networking-config/README.md) `## default-deny`)
- gateway-fronted pods need an ingress allow from `reserved:ingress` with no port restriction (the `allow-ingress-proxy-egress` CCNP is load-bearing — without it the L7LB's route→upstream dial 403s), and a rule for the server's ingress doesn't cover the client's egress: default-deny hits both halves of a connection

## 5. Secrets (if needed)

Credentials come from the secrets server: add the payload to `cluster/local/secrets/locals.tf` + an `upload` block in `main.tf`, then an ExternalSecret referencing `ClusterSecretStore/main` (see `backups-config/velero-s3-credentials.external-secret.yaml` for the shape). The ClusterSecretStore's `conditions` list must include your namespace.

## 6. Wiring

- **namespace**: plain manifest in `namespaces/` **and register it in `namespaces/kustomization.yaml`** — the list is explicit, so an unregistered `*.namespace.yaml` is silently not applied and everything depending on the namespace hangs on `namespaces "<name>" not found`. Prune is deliberately false there
- **helm release**: in the relevant `<thing>/` dir; **CRs/config** in the matching `<thing>-config/` dir (O2 dashboards/alerts sync via the `observability-config/openobserve-sync/` Job)
- **custom resources**: if operator-managed, add `healthCheckExprs` to the owning kustomization (copy from the CEL cheatsheet — see the Flux API traps in [manifests/bases/flux/README.md](../../manifests/bases/flux/README.md))
- **scheduling on the ctrl node** (the log agent's apiserver audit-log tail, talos-backup the second): pods newly scheduled on ctrl need a toleration for `node-role.kubernetes.io/control-plane:NoSchedule` (nothing runs there by default; talos-backup reaches the ctrl apid from a work node — no toleration); the pod's **namespace goes in `kubernetesTalosAPIAccess.allowedKubernetesNamespaces`** in `cluster/local/nodes/templates/ctrl.tftpl.yaml` **only if it consumes the Talos API directly**. Image pulls are not gated by that list (pull verification lives in `ImageVerificationConfig` signature rules). Editing that template is a machine-config change = **full rebuild**. Host-path reads of root-owned dirs need a capability beyond the dropped-ALL baseline — `DAC_READ_SEARCH` for 0600 audit logs — so the workload's PolicyException gains `disallow-capabilities-strict`.

## 7. When admission rejects something you can't fix

Controllers that generate non-compliant pods with no config knobs (e.g. an operator's config-reloader sidecar) get a **PolicyException** in `policies-config/`: scoped by namespace + name prefix, with the rationale recorded in the group README (comment rules: the `writing-yaml` skill, Comments section). Don't reach for exceptions for workloads you control — fix the workload.

### Quota vs exception: ResourceQuota ignores kyverno PolicyExceptions

A PolicyException exempts a pod from **kyverno** policies only — **ResourceQuota admission is not skipped**. An exception-exempt container with no resources still fails the namespace's `compute` quota (`FailedCreate: failed quota: compute: must specify limits.cpu for: <container>`); the wedge surfaces only when something rolls the controller: the old pod is deleted, the create is denied, the workload is down.

Fix pattern: a `LimitRange/compute-defaults` in the namespace (Container `default`/`defaultRequest` sized from an audit of the exempt container) — LimitRange is the only defaults source for exception-exempt containers (example: `observability-config/logging.limit-range.yaml`, defaults sized from an exempt sidecar's audit). Also expect it for velero's data-mover hosting pods, which hardcode `TerminationGracePeriodSeconds: 0` in velero's source — that's why the velero PolicyException carries `require-graceful-termination` ([runbooks/local/velero-backups.md](velero-backups.md)).

Operational notes:

- **An STS's pod-create retry backoff after a quota-denied FailedCreate is long** — no recreate attempt within 15m. Once the LimitRange lands, force the path with a manifest-driven nudge (`flux reconcile kustomization <group>-config --with-source` re-applies the CR; the operator re-syncs the STS and the pod creates cleanly with defaulted resources).
- Distinct symptom space: quota denials show `exceeded quota`/`failed quota` in controller events, kyverno denials show `Policy <name> failed` — same pod never created, different owner of the refusal.

### Quota-ordering deadlock: the bump the workload needs can't land before the workload

The quota bump for a new workload lives in `<group>-config/`, which `dependsOn: [<group>]` — if the new pods don't fit under the old quota they sit StartError/FailedCreate while the config kustomization waits on a group that can't go Ready. Break the cycle out-of-band: `kubectl apply -f` the two declared quota manifests mid-rollout (the manifests are already the source of truth; flux adopts the identical spec — no drift). Plan the apply as part of any bump-and-adopt change needing its own quota headroom.

### Runtime: the exec deny-list

Admission covers pod specs; the tetragon `exec-deny-list-*` TracingPolicies kill runtime shell execs in the deny-listed namespaces. Both layers move together or the scope story lies.

- A new release in a deny-listed namespace is out of scope until its label joins the policy's selector values — check the scope table ([security-config README](../../manifests/bases/security-config/README.md) `## exec-deny-list scopes`).
- An entrypoint exec chain that needs a shell can't be in scope: enforcement kills it at startup (strimzi precedent — its `env → bash → script` entrypoint stays out, with coverage carried by admission + exec-inventory instead).
- The binary list is verbatim `deny-shell-entrypoint`'s: change both in the same edit.
- Verify scope with `tetragon_probe <policy>` (exit 137, NENFORCE +1).

## 8. Verify

```
yaml_lint                                       # parse-check
helm_verify                                     # values render check (every group overlay's HelmReleases)
cr_validate <file-or-dir>                       # server-side dry-run of new/changed CRs
flux_wait                                       # reconcile from the root + poll
```

Then the final checks: helmreleases green (`helm_wait -c <ns> <name>` per release), `policy_report` → failures 0, no stale reports. If the workload exposes metrics: add a scrape job to the gateway collector's `prometheus` receiver (`manifests/clusters/local/observability/openobserve-collector-gateway-values.yaml` — `kubernetes_sd` + keep-rules on namespace/instance/name labels and port name; the `valkey-operator` job is the template; the ServiceMonitor CRD is not installed) — verification via `prometheus_query` (O2-backed). If it should alert: add a detector JSON to `observability-config/openobserve-sync/alerts/` — the alerts CM hash re-triggers the sync Job into O2; delivery is O2 SMTP → `mailpit` (http://mail.cloud.test).

---

*Agent entry point: the `add-workload` skill in `.agents/skills/add-workload/`.*
