---
name: skill-improvement
description: Modifying existing agent skills — keeping the thin-dispatcher shape, the frontmatter trigger language, the trap list, and the size budget current. Load when a skill's steps, triggers, or trap list need updating, or when session learnings contradict one.
---

# Improving skills

Skills live in `.agents/skills/<name>/SKILL.md` with `name`/`description` frontmatter. The `skill` tool discovers them by description, so a skill needs no registration anywhere; the frontmatter is the whole contract. A skill stays self-sufficient for its trigger.

## 1. What a change to a skill must keep true

- **The description is the trigger surface**: it is what gets matched ("Load when…"). New triggers, scope changes, or renamed procedures update the description first and the body second. Keep it at 40 words or fewer, with its trigger words and helper names.
- **Thin dispatcher**: steps, commands, and traps only. No narrative, and no example output unless a result can't be read without it.
- **Skill = procedure, runbook = facts + lessons**: where they overlap, the skill holds the steps and the runbook (`runbooks/local/`) holds the facts and post-mortem lessons, stated as facts. Link, don't duplicate.
- **Traps are rule + short reason**: a landmine that cost a debugging round joins the owning skill's trap list in the same change. Per-group landmines live in the nearest README's `### Traps` (see the `troubleshooting` skill's routing); link, don't duplicate.
- **Facts, not history**: state the current rule. No issue refs, no dates, no "as of", no history phrasing; the dated story and the refs go in `CHANGELOG.md`, commits, PRs, and issues. The `docs-sweep` writing rules apply to skills verbatim.
- **Tight prose**: full sentences, no filler. Bold only rule names and lead words. Bullets unless a table has 3+ real columns. Code blocks hold commands, with short trailing `#` notes. Keep Markdown links.
- **Budget**: each SKILL.md is at most 6,000 bytes. Over budget means compress, or move facts to the paired runbook; never drop a rule or trap.

## 2. Sync points (a skill edit isn't done until these match)

- **Paired runbook**: if the skill links `runbooks/local/<topic>.md`, the procedure change lands in both in the same edit.
- **Cross-references**: skills link each other (`platform-workflow` → `reconcile-stuck`, `making-a-commit` → `opening-a-pull-request`) and cite each other's sections (`making-a-commit` §0, the `writing-yaml` Comments section). A rename, renumber, or scope change sweeps those links: grep the skill name across `AGENTS.md`, `.agents/`, `.opencode/`, `runbooks/`, `manifests/`, and `tools/bin/`.
- **Tool mentions**: `agent_lint` FAILs any `tools/bin` script that no skill or AGENTS.md names, so never trim a helper's last mention.

## 3. Procedure

1. Read the target skill and its runbook before editing. Match the structure: numbered steps, fenced command blocks, and a `## Full detail` link at the bottom when a runbook exists.
2. Edit in place: replace the stale step or trap; don't append paragraphs.
3. Update the sync points above.
4. Verify: `agent_lint <each touched SKILL.md and runbook>` exits 0. It checks that frontmatter parses with `name` == directory, that relative links resolve (`../../../runbooks/...` from `.agents/skills/<name>/`), the byte and description budgets, dates, removed-component names, and tool mentions. Ref and history-phrasing hits are WARNs; fix the ones on lines you wrote.
5. Add the CHANGELOG line for the change that motivated the edit (rule + why + ref).

## 4. Adding vs editing

A recurring procedure that fits no existing skill proposes a new skill to the human; the frontmatter is all it needs. A near-duplicate of an existing skill extends that skill instead, because skill sprawl is the failure mode.
