---
name: making-a-commit
description: Conventional commits for this repo — scope-prefixed summaries, cmdshift/platform#N refs, natural splits, docs and the agent_lint gate in the same change, and commit/push by explicit human permission. Load when a change is green and ready to commit.
---

# Making a commit

## 0. Gate: commit by permission only

The agent's job ends at a green reconcile with the docs swept. Then **propose** the commit (message + natural split) and **stop: wait for the human's explicit approval before running `git commit`/`git push`**. The wait exists for review: the human needs time to read the diff, and a go-ahead given before they have reviewed it bypasses the check rather than speeding the commit up. Don't commit proactively, don't push without approval, and never re-run a commit the human paused.

## 1. Pre-commit gates

- Reconcile is green: `kubectl get helmreleases -A` all True, `policy_report` failures 0.
- Docs swept: the surfaces this change made stale (CHANGELOG, group README, runbook, skill trap lists, a `tools/bin` script's `--help` and its `tools/bin/README.md` row) are updated **in the same change**. Docs are part of the change, not a follow-up.
- **`agent_lint <every touched doc or tools/bin path>` exits 0** whenever the change touches skills, AGENTS.md, `.opencode/agents/`, `opencode.jsonc`, runbooks, READMEs, cloud notes, or `tools/bin`. Budgets, dates, links, and tool mentions FAIL; fix ref and history-phrasing WARNs on lines the change wrote. Name the paths: the gate covers what this change touched.
- `git status` is clean of unintended files: `.temp/` scratch and kubeconfigs never land (they live under the gitignored `cluster/local/.temp/`).
- `git diff` reviewed: stage only intended files.

## 2. Message format

Conventional-commit style, matching the history:

```
<scope>: <summary> (cmdshift/platform#<n>)
```

- **Scope** is the owning group or area: `policies:`, `observability:`, `backups:`, `networking:`, `docs:`, or `feat:`/`fix:` for cross-cutting changes. Both shapes have precedent; match what the change most belongs to.
- **Summary** is imperative, lowercase, with no trailing period, and carries the *what* in one line (e.g. `policies: auto-generate PDBs for multi-replica workloads (cmdshift/platform#<n>)`).
- **Refs are fully qualified**: `cmdshift/platform#N`, never a bare `#N`. Commits, PRs, issues, and CHANGELOG carry refs; the timeless docs don't.
- **Body** (when needed): the *why* and the landmines hit, in short bullets. The dated line lives in CHANGELOG, so the body stays lean.

## 3. Natural splits

One logical change per commit. Docs and code for the same change usually land together; a docs-only sweep of unrelated rot can be its own `docs:` commit. A multi-group batched pass (e.g. a sizing sweep) stays one commit, because splitting it by group leaves history unreconstructable. Look at the last ~10 commits before deviating from the house pattern.

## 4. Commit signing

If the developer normally signs commits (the gpg.format setting in `git config`), commits **must be signed**: never strip, bypass, or fall back to unsigned. If signing fails (gpg agent timeout, passphrase prompt, `gpg failed to sign the data`), **stop and hand it back to the human**. Don't troubleshoot gpg, restart agents, cache passphrases, or work around it (no `-c commit.gpgsign=false`, no env-var cache tricks). Signing setup is the developer's local environment, not the repo's, and a failed sign usually just needs the human's touch or ID unlock. **If the human isn't present, stop and wait**: an unsigned commit is not an alternative, and neither is a retry loop.

## 5. Branch discipline

The branch rule (`feat/<topic>` / `fix/<topic>`, never `main`) is created and verified upstream: `platform-workflow` step 0 / `planning-changes` §0. Push only after the human approves; the PR step is the `opening-a-pull-request` skill.
