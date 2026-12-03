# tools/bin

Helper scripts for this repo's repeated plumbing. `direnv` puts this directory on PATH: invoke `<name>` inside the repo, `tools/bin/<name>` elsewhere. `<name> --help` is the reference for each tool: usage, defaults, exit codes, and gotchas. Authoring rules: the [`writing-bash` skill](../../.agents/skills/writing-bash/SKILL.md).

## Conventions

- **Pure bash + accepted CLIs**: no python, ruby, node, or other interpreter inside a script. If bash, `awk`/`sed`, and a CLI can't do it, reconsider the approach.
- **`-h`/`--help`** prints the header comment block and exits 0 before any side effect (no port-forward, no cluster call). Passthrough wrappers (`rustfs`, `cilium_test`) intercept only a leading `-h`/`--help`; a later one reaches the wrapped CLI (`rustfs ls --help`).
- **Exit codes are the contract**: 0 = done/green, 1 = timeout or terminal failure with a diagnose hint, 2 = usage error; per-tool deviations are in `--help`. Wrap tools in `until`/`if` instead of parsing output. Polls are bounded and echo progress.
- **Failures inside a wait loop** land in the exit-1 diagnose path; `set -e` + pipefail on a failed command substitution must never silently kill the script. A subshell `exit N` inside `out=$(fn | jq …)` doesn't reach the caller when the pipeline's status is checked: make the call a standalone assignment (`json=$(fn)`).
- **Bad input** prints `usage: …` to stderr and exits 2: unknown flags, missing values, non-integer counts, and nonexistent paths are rejected up front, so a typo never reads as a name filter, an unbounded loop, corrupted awk input, or an empty green run.
- **Units are normalized per script**: naive awk parses `1Gi` as `1` and `2` CPU cores as `2m`.
- **Host-portable**: time math is bash arithmetic off `date +%s` (never darwin-only `date -v` or GNU-only `date -d`); non-integer durations are rejected first, because a float in `$(( ))` aborts before `|| usage` fires. Random local ports are `$RANDOM` over disjoint windows (`prometheus_query` 20000-20999, `log_query` 21000-21999, `tetragon_probe` 22000-22999); no BSD-only `jot`.
- **Bash parses `a || b && c` as `(a || b) && c`**: group a fallback (`{ cd …; pwd; }`) wherever `||` chains with `&&`, or it runs on the success path too.
- **Promote repeated plumbing** to a script here (`writing-bash` skill).
- **O2 plumbing**: `prometheus_query` (PromQL) and `log_query` (SQL) own the OpenObserve port-forwards; `metrics_summary`, `cpu_audit`, and `exec_inventory` ride them. `memory_audit` and `request_audit` are kubectl-based.
- **Sizing audits, by question**: near a limit → `memory_audit` / `cpu_audit`; requests honest for scheduling → `request_audit`; what the recommender suggests → `vpa_recs`. Judge trends, not snapshots: the first ~3h of a fresh cluster is a ramp.
- **Dependencies**: `kubectl`, `jq`, `yq`; `helm` + `git` for `helm_verify`; the `velero` / `cilium` CLIs for their tools; `docker` for `rustfs` and `kopia_verify`; `gh` for `temp_prune`. Install: `brew bundle --file=tools/Brewfile`.

## Quick reference

| tool | one-liner |
|---|---|
| `yaml_lint` | parse-check YAML manifests (pre-reconcile lint) |
| `kustomization_audit` | every yaml in a kustomize dir is registered in its kustomization.yaml (pre-reconcile) |
| `dependency_audit` | flux `dependsOn` graph vs what each group renders: CRD providers, cross-group refs, tetragon gate, cycles (offline) |
| `helm_verify` | render HelmReleases' values via `helm template`; bare = every group overlay |
| `cr_validate` | server-side dry-run of CRs against on-cluster CRD schemas + admission |
| `dryrun_check` | kustomize build + per-object server-side dry-run, reporting every failing object |
| `sync_wait` | wait until changed manifests have landed in the flux bucket |
| `flux_wait` | reconcile from the root + bounded poll to all-green |
| `helm_wait` | reconcile one HelmRelease + bounded poll; exits fast on terminal failure |
| `flux_triage` | convergence scoreboard: kustomization revision lag + HelmRelease verdicts |
| `flux_unstick` | suspend/resume/annotate a kustomization stuck behind an in-flight health-check wait |
| `pod_status` | pod table with restarts + last exit code/reason (crashloop triage) |
| `memory_audit` | memory usage-vs-limits table |
| `cpu_audit` | CPU throttling top-N + usage-vs-limits table |
| `request_audit` | usage-vs-requests table, memory + CPU (scheduling side) |
| `vpa_recs` | VPA recommendations vs current requests (sizing evidence) |
| `policy_report` | PolicyReport summary + stale-report detection (`--clean` deletes them) |
| `tetragon_probe` | prove a deny-list TracingPolicy kills: labeled probe pods + counter deltas + FILTERID (`0` warns); `--all-values` probes every In-selector value |
| `prometheus_query` | PromQL against O2, port-forward handled; explicit ranges, `-a` alert states |
| `metrics_summary` | post-scrape-change gate: per-family up-target counts |
| `log_query` | O2 SQL log search, port-forward handled |
| `exec_inventory` | tetragon exec inventory: per-namespace/binary counts over a window |
| `mailpit` | alert emails: newest subjects, `-q` subject search, `-s`/`-b` bodies |
| `velero_wait` | poll a velero backup/restore to Completed; stops early on terminal phases |
| `rustfs` | rustfs `rc` CLI inside the storage container, alias preset |
| `kopia_verify` | read-only kopia CLI (throwaway container) against one velero kopia repo |
| `cilium_test` | `cilium connectivity test` with temp admission scaffolding |
| `bench` | episodic kube-bench CIS scan (one-shot Job pair + temp scaffolding) |
| `agent_lint` | lint the agent docs: budgets, refs/history (WARN; refs also cover openobserve-sync payloads + scripts — prefixed/URL ref forms only, bare #N is a hex color there), frontmatter, config, links, dates, tools, removed components |
| `temp_prune` | list `.agents/temp` scratch by size/age; flag stale + closed-issue entries; delete only with `--delete` |
