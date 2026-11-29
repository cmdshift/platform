---
name: opening-a-pull-request
description: PR mechanics for this repo — pre-PR verification gates, title/body conventions, closing or referencing the target issue with cmdshift/platform#N, and the docs-in-same-branch requirement. Load when the change is committed and ready for review.
---

# Opening a pull request

## 0. Gates before the PR

- All commits are on the feature branch, and the `making-a-commit` pre-commit gates held for each (reconcile green, docs swept, `agent_lint <touched paths>` exit 0, clean status). The PR adds one bar: a change isn't PR-ready until the docs it invalidated are in the branch (AGENTS.md → Do list).
- Final on-cluster verification: `kubectl get helmreleases -A` all True, `policy_report` failures 0. State the results in the PR body so reviewers don't re-derive them.

## 1. Title and body

- **Title** = the primary commit's summary, same convention: `<scope>: <summary> (cmdshift/platform#N)`.
- **Body**:
  - *What + why*: a short paragraph. The landmines hit belong here (or a pointer into CHANGELOG) so the reviewer sees the debugging that produced the diff.
  - **Issue linkage**: `Closes cmdshift/platform#N` when the PR fully resolves the issue (auto-closes on merge); `Refs cmdshift/platform#N` for partial work or context. Never a bare `#N`.
  - *Verification*: the checks run and their results (reconcile green, `policy_report`, `agent_lint`, drill outputs).
  - *Docs touched*: the surfaces updated (CHANGELOG, READMEs, runbooks, skills, `tools/bin` help) so the reviewer can confirm the sweep.

## 2. Mechanics

```
gh pr create --repo cmdshift/platform --base main --head <branch> --title "..." --body "..."
```

- Squash-merge is the house pattern (history shows `Merge pull request #N from cmdshift/<branch>` with clean scoped commits). The PR title becomes the history entry, so it carries the issue ref.
- The human reviews and merges. The agent's job ends at the proposed PR: ask before creating it, same as commits.

## 3. After merge

Watch the merge's effect on the cluster. A `main` merge is what the sync container mirrors; the post-merge reconcile is normally a no-op re-confirm, since the feature branch was already reconciled. Follow-ups surfaced in review that won't land now are filed via the `file-issue` skill. While the PR is still **open** (new commits or review feedback), the `refining-a-pull-request` skill owns the loop: description-drift sync and change-request triage.
