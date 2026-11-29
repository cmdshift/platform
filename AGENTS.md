# AGENTS.md

Platform manifests for a Talos-in-Docker local test cluster (terraform in `cluster/local`). Flux v2 deploys everything in `manifests/` (bases + clusters overlay); there is no `kubectl apply`. Out-of-cluster companions (`*.cloud.test`): rustfs S3 (`s3.cloud.test`), secrets server, sync container (mirrors manifests into the flux bucket), mailpit (alerts at http://mail.cloud.test), trivy scanner, rauthy (`auth.cloud.test`, OIDC issuer for the kube-apiserver; `access/` maps its `groups` claim to RBAC). Topology: [cluster/local/README.md](cluster/local/README.md), [manifests/README.md](manifests/README.md).

## Skills, subagents, scratch

- **Skills** (`.agents/skills/`, matched by description): load one instead of improvising. Entrypoints: `platform-workflow` (any manifest change) and `troubleshooting` (something broke). Runbooks: `runbooks/local/`.
- **Subagents** (`.opencode/agents/`; loop in the `planning-changes` skill): `planner` writes a section's detail checklist, `executor` runs it and escalates surprises, `verifier` checks the result read-only against artifacts. All git stays with the primary agent.
- **Scratch** lives only in `.agents/temp/` (gitignored by its checked-in marker): plans in `plans/`, the per-issue checklist and decisions ledger in `issues/<issue>.md` (front-load read-only recon, update as steps land), cached fetches and clones in `cache/`. `temp_prune` lists stale scratch and deletes only with `--delete`. `cluster/local/.temp/` belongs to `.envrc`/terraform.
- **Plan mode** writes plans to `.agents/temp/plans/`; the project config replaces the default plan dir. Ignore the built-in `~/.opencode/plan` path and its "outside the Plan directory" denial message; `.agents/temp/` writes succeed.

## Delegation

The primary agent keeps its context small by delegating to fresh-context subagents.

- **Always delegate**: codebase recon (`explore`), observability queries, waits and reconcile polling (`general`), reading runbooks and other large docs, the docs sweep (`docs-sweep` skill), and issue filing (`file-issue` skill).
- **Delegated skills**: the primary agent never loads `observability`, `cluster-rebuild`, `velero-ops`, `cilium-test`, `rustfs-ops`, `resource-sizing`, `crashloop-investigation`, `adopt-chart`, or `add-workload`; the subagent doing the work loads them. The `planner` loads the authoring skills (`add-workload`, `adopt-chart`, `resource-sizing`) and carries their rules into the detail plan.
- **Capped returns**: ask every subagent for at most ~300 words of findings and paths; longer detail goes to a file under `.agents/temp/` that the return names.

## Landmines: grep the nearest README

Grep `^## <component>` in the README nearest the thing you touch, then read that section plus the `## <group>` section, not the whole file. READMEs: `manifests/bases/<group>/README.md` (chart traps, group decisions), [manifests/bases/flux/README.md](manifests/bases/flux/README.md) (flux API, pipeline mechanics), [cluster/local/README.md](cluster/local/README.md) (terraform/docker traps), [manifests/README.md](manifests/README.md) (cross-cutting conventions, dependency order, hardening deviations).

## Rules

[opencode.jsonc](opencode.jsonc) denies or prompts on some commands for every agent; never route around a deny or prompt. The `executor` also has `git *` denied; `planner` and `verifier` are open by design and hold their rules by prompt. Every rule below, plus shell redirects, `kubectl apply` drift, and docker mutations, is yours to hold.

### Do

- **`-chdir`-style flags, never `cd`** (`terraform -chdir=cluster/local/<module> validate`); cwd is the repo root.
- **Push back** on bad ideas with rationale, **weigh security** (secrets, RBAC breadth, admission, network policy), and **ask** when instructions are ambiguous.
- **Keep a session checklist current** (tracked issues: the Scratch ledger).
- **Use `tools/bin` helpers first**: they are on PATH via direnv, so invoke bare `<name>`; reference: [tools/bin/README.md](tools/bin/README.md). Promote repeated plumbing to a script (`writing-bash` skill).
- **Minimize comments; find the rationale before overriding "odd" config**, at the value or in the group README (`writing-yaml` skill; [runbooks/local/code-comments.md](runbooks/local/code-comments.md)).
- **Feature branch** (`feat/<topic>` / `fix/<topic>`); never commit to `main`; the human merges.
- **Keep docs in the change**: a change isn't ready to commit or PR until the docs it made stale are updated (Docs map; `docs-sweep` skill).
- **Bound every wait**: estimate it, cap the poll at ~2× the estimate, and fail fast on early errors (StartError, admission denial, failed mounts at t=10s) instead of waiting out a timeout. Use the bounded helpers (`flux_wait`/`helm_wait`/`velero_wait`/`sync_wait`/`bench`); never sleep loops or blind polls.
- **Cache fetches in `.agents/temp/cache/`**: re-hitting endpoints trips rate limits (rauthy 429s); clone rather than hammer raw URLs.
- **Size on evidence**: lean requests (10-50m CPU), generous CPU limits (200m-2000m), memory request ≈ P99 × 1.2, limit 1.5 × request; deviations carry rationale at the value (`resource-sizing` skill).
- **Check flux API shapes against the on-cluster CRD schema**: undeclared fields wedge the root dry-run ([manifests/bases/flux/README.md](manifests/bases/flux/README.md)).

### Don't

- **Never work around internet network/DNS failures**: stop and flag the unreachable endpoint for the human; no mirrors, resolver rewrites, or forced IPs; use what's cached.
- **No host-root paths**: the docker socket is the sanctioned surface for companions and volumes.
- **Never write outside the repo**, shell redirects included (no `/tmp`, no `~/.opencode/plan`); give tools that default elsewhere (image generation) an `.agents/temp/` path.
- **Never re-export `KUBECONFIG`**: direnv sets it; stubborn tools get `--kubeconfig`.
- **Never commit without explicit approval**: propose the commit (message + split) and wait (`making-a-commit` skill).
- **Never live-patch** (`kubectl edit`/`patch`, `talosctl patch`/`edit`, `docker exec` mutations): change the manifest or terraform and reconcile, and note a pending rebuild in the tracking issue. Exception: flux root `local`/`main` edits during a wedge.
- **Never write bare issue refs**: CHANGELOG entries, commits, PRs, and issues use `cmdshift/platform#N` (so cross-repo refs can't be confused); SHAs stay SHAs. Other docs carry no refs.
- **Never suspend kustomizations**: a suspended tree breaks the one-shot rebuild.
- **Never delete backups with kubectl**: backup-sync resurrects them; use `velero backup delete`.
- **Never `rc rm --recursive`**: it silently removes nothing; use `rc object remove` per key or `rc mirror --remove` (`rustfs-ops` skill).

## Docs map

Hit a landmine, spent a debugging round, or made a decision with rationale: write it down in the same change.

- **Timeless docs** state current facts, with no refs and no history: the Landmines READMEs, `manifests/clusters/cloud/notes.md` (cloud differences), `runbooks/local/` (procedures and lessons), and skill trap lists (`skill-improvement` skill).
- **`CHANGELOG.md`** is the only dated doc: one line per entry (rule + why + `cmdshift/platform#N`), forward-only.
- **Markers** like `# remove in the cloud` are the truth at the value; docs carry the why and the cloud-side action.
