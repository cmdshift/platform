---
name: planning-changes
description: "How to plan a change before touching manifests: map the issue to owning surfaces (group vs -config), check rationale, sequence dependency groups, anticipate docs, branch first, run the planner/executor/verifier loop. Load when starting any non-trivial change or pulling an issue."
---

# Planning changes

Plan before editing: a change to `manifests/` reconciles through the whole flux tree, so a wrong surface costs a wedged dependency chain, not a failed file.

## 0. Branch first

Never work on `main`. Create `feat/<topic>` or `fix/<topic>` before the first edit (enforced convention; merge history is the precedent). If `gh issue view` says work is planned, the branch exists before any manifest changes.

## 1. Map the issue to surfaces

- **Which group owns it?** Every workload lives in one group dir (`networking/`, `observability/`, `backups/`, …). Cluster-protection and cross-cutting objects (PolicyExceptions, quotas, PDBs, limit ranges) live in the `-config/` dir of the group that depends on them: `policies-config/` owns cluster-protection, `<group>-config/` owns that group's CR-managed specs and quota objects.
- **Read the README section, then the manifests.** Grep `^## <component>` in `manifests/bases/<group>/README.md`; read that section plus `## <group>`. Find the **rationale** before deciding existing config is wrong: deliberate decisions sit in the README and at the value (e.g. why `mirror.sh` passes `--remove`).
- **Sweep for prior art**: skill trap lists, README `### Traps`, `manifests/README.md`, and `CHANGELOG.md`. A landmine hit before is written down; re-deriving it wastes rounds. Delegate the recon to `explore` (AGENTS.md → Delegation).

## 2. Sequence the dependency order

- An operator group (`<group>/`) reconciles before its config group (`<group>-config/`); the root kustomization wires `dependsOn`. A CR whose CRDs ship in a later group wedges the tree, so check `sources/` + `crds/` first when adopting anything new (the `adopt-chart` skill owns that checklist).
- A new kustomization needs an inner `kustomization.yaml`, a root `<group>.yaml` Kustomization CR, a root list entry, and `dependsOn` on the right parents. Use an existing `-config/` group as the template.
- Distinguish **operator workloads** (helm values) from **CR-managed workloads** (pods an operator spawns from a CR, e.g. a CNPG `Cluster` or strimzi `Kafka`): their resources and security contexts go in the CR spec, not helm values. [manifests/bases/datastores/README.md](../../../manifests/bases/datastores/README.md) tracks the operators and their pending first CRs.

## 3. Anticipate the full loop

- New workload → `add-workload` (admission is Deny-mode; hook jobs included). Chart add or bump → `adopt-chart`. Resources → `resource-sizing`. The primary agent never loads these; the planner does and copies their rules into the detail plan.
- **Docs are part of the plan**: a decision, a landmine, or a changed procedure makes docs stale (CHANGELOG line, README section, runbook, skill trap list). Plan the edits up front (`docs-sweep` skill).
- Follow-ups that don't belong in this change get filed (`file-issue` skill). Pending rebuilds go in the tracking issue.

## 4. Root plan, then one detail plan per section

- **Root plan** (`.agents/temp/plans/<issue>-<topic>.md`): the source issue, the decisions made with the human (attributed, so subagents don't relitigate them), and numbered **sections**. It stays a table of contents: one paragraph and a rough `- [ ]` list per section. Full detail lives only in the detail plans.
- **Chunk by logical boundary, not size**: one resource, chart, or migration per section. Sections that look independent often aren't (a migration needs its schema), so order sections by dependency and expand and dispatch in that order; never parallel-expand sections whose inputs depend on each other.
- **Planner** (`.opencode/agents/planner.md`) writes one self-sufficient detail plan per section, e.g. `.agents/temp/plans/<issue>-section-<n>-<name>.md`: granular `- [ ]` items (one edit, command, or verification each, with exact files and commands), traps, and artifact-shaped done criteria (file content, command outcome, on-cluster state) the verifier can confirm without git. A section that edits docs starts with a before-snapshot item (copy each in-scope file to `.agents/temp/cache/<issue>/before/<repo-path>`) and includes a rule map: each old rule or trap → its place in the new file, or its recorded destination.
- **Executor** (`.opencode/agents/executor.md`) runs one detail plan at a time, ticking each box as its step completes and verifies, so an interrupted run leaves a resume point. It time-boxes troubleshooting to 5 minutes, then writes `## Blockers` and escalates; re-invoke the planner with current state. The plan stays the single source of truth.
- **Verifier** (`.opencode/agents/verifier.md`) checks every ticked item against files on disk and cluster state (read-only, no git). For doc sections it inventories each before-snapshot's rules and FAILs any rule missing from the new file without a recorded destination. Its PASS/FAIL-per-item report goes to `.agents/temp/cache/<issue>/verify-<plan-file-name>`. Run it between sections and before proposing a commit, so errors don't compound.
- **Capped returns**: every subagent returns at most ~300 words of findings and paths; detail stays in the plan, report, or a file under `.agents/temp/`.
- Confirm the root plan's section split with the human before dispatching planners. Single-file fixes skip the plan ritual.
- **All git stays with the primary agent**: subagents never branch, add, commit, push, or stash (the executor by a `git *` permission deny, the planner and verifier by prompt rule). The primary agent creates the feature branch before dispatching an executor and owns commit and push after the human approves.
