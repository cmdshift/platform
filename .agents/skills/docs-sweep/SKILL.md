---
name: docs-sweep
description: Dispatch a subagent to sweep the docs surfaces (CHANGELOG, group READMEs, runbooks, skills, tools/bin, cloud notes) with the session's learnings. Load when a landmine was hit, a debugging round was spent, a decision was made, or before commit/PR.
---

# Docs sweep

Docs are part of the change and gate every commit and PR (AGENTS.md → Do list, Docs map). Collect the learnings, dispatch a subagent, and review its edits when it reports.

## 1. Collect the learnings inventory (main session, minutes)

Write one bullet per learning, facts only: what was hit, what cost a debugging round, what was decided and why, and the file or value it applies to. Name the tracking issue once; its ref goes only into the CHANGELOG line. An empty inventory means no dispatch, because not every change produces docs.

## 2. Dispatch the subagent

Use the `subagent` tool with `agent: general`. Prompt skeleton (fill the brackets, pass the inventory verbatim):

```
DOCS-ONLY work in this repo: no code, no manifests, no git, and no cluster command
that mutates anything. Update the docs from the learnings inventory below.

Issue: cmdshift/platform#<n>
Inventory:
<verbatim bullets>

Surfaces (pick by what the learnings touch; AGENTS.md → Docs map):
- CHANGELOG.md: the only dated doc, newest first. A new entry is one line
  (rule + why + cmdshift/platform#<n>) under today's dated heading. Never
  rewrite or archive old entries.
- manifests/bases/<group>/README.md: `## <group>` (group-wide) first, then one
  `## <component>` each, holding `### Traps`, then `### Facts`, then optional
  `### Sizing` / `### Ops`. A component section over 3,200 B splits into `## <component> <aspect>` sections (own `### Traps`/`### Facts`/`### Sizing`, each still found by `grep '^## <component>'`; a section may hold only `### Sizing`). manifests/README.md (cross-cutting conventions, the
  hardening-deviations baseline) uses `## <topic>` in the same shape;
  cluster/local/**/README.md uses `## <module/component>`.
- runbooks/local/*.md: procedures, plus post-mortem lessons stated as facts.
- .agents/skills/*/SKILL.md: sync any skill whose trigger, steps, or traps
  changed. A skill holds steps, commands, and traps (rule + short reason); its
  runbook holds facts and lessons (the skill-improvement skill).
- tools/bin/<name> header block (what `--help` prints): usage, defaults, exit
  codes, gotchas. tools/bin/README.md is a one-line index row per tool.
- manifests/clusters/cloud/notes.md: what the cloud cluster does differently,
  in the same component layout.

Writing rules:
- Facts, not history: state the current rule and delete the old one with its
  story (git keeps it). No "as of" and no history phrasing (`agent_lint` lists
  the patterns).
- No issue refs and no dates outside CHANGELOG.md. Upstream owner/repo refs may
  stay in a trap.
- Replace, don't append: edit the owning section in place and merge into an
  existing trap. Never add an "update" paragraph. Content with an owner gets a
  link, not a copy.
- Keep evidence numbers (observed usage, error strings, versions) with the value
  they justify.
- Tight prose: full sentences, no filler. Bold only rule names and lead words.
  Bullets unless a table has 3+ real columns. Code blocks hold commands only,
  with short trailing # notes. Keep Markdown links.
- Budgets (bytes): README `##` section 3,200, SKILL.md 6,000, AGENTS.md 10,000;
  skill description 40 words. Over budget: compress, or move facts to the owning
  runbook. Never drop a rule or trap.
- Read the target before editing and match its shape. In a README, grep
  `^## <component>` and read that section plus `## <group>`.
- Pending rebuilds go in the tracking issue, never in docs.

Verify before reporting: re-read each edit against the inventory, then run
`agent_lint <every file you touched>`. It must exit 0; fix any ref or history
WARN on lines you wrote and list the rest.

Report back in at most ~300 words: per surface, what changed and why, plus any
inventory item you could not place.
```

## 3. Gate

The subagent's edits land in the working tree. When it reports, review them (`git diff` on the doc files), resolve its "could not place" items, and fold the sweep into the commit proposal. A change is not ready to commit or PR until the docs it made stale are in the same branch.
