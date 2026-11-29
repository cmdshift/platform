---
name: file-issue
description: Dispatch a subagent to file a GitHub issue on cmdshift/platform when a follow-up, refactor idea, or recurring failure surfaces (rebuild races, rot traps, tooling gaps). Load when the user says "file an issue" or an out-of-scope finding deserves tracking.
---

# File issue

Hand the finding to a subagent, then report the issue number when it lands.

## 1. Collect the finding (main session, minutes)

Facts only, one bullet each:

- what was observed (error strings, timings, which resource or tool) and whether it self-healed
- what the follow-up is (refactor, decomposition, hardening, tooling) and why now
- evidence pointers: file paths, commands, live output snippets, related `cmdshift/platform#N` issues
- proposed acceptance criteria if obvious; otherwise the subagent drafts them from the evidence

An empty finding means no dispatch. If the issue is a docs fix, dispatch `docs-sweep` instead.

## 2. Dispatch the subagent

Use the `subagent` tool with `agent: general`. Prompt skeleton (fill the brackets, pass the finding verbatim):

```
File ONE GitHub issue in this repo (cmdshift/platform) from the finding below. gh is
authenticated; the repo is the cwd's origin. This is issue creation only: no code,
manifest, docs, or cluster changes.

Finding:
<verbatim bullets>

Procedure:
1. Search first: `gh issue list --state open --search <keywords>`. If a live issue
   already covers it, STOP and report the existing number instead of filing a duplicate.
2. Ground the issue in the evidence (grep the named files, read the referenced manifests)
   so the body quotes real paths and commands, not guesses. Don't invent versions or
   error strings; use only what the finding or your verification shows.
3. `gh issue create --title <title> --body-file -` with a body structured as:
   - **What**: observed behavior with evidence (error strings, live output)
   - **Why**: the cost or risk, and why it's tracked rather than fixed in passing
   - **Proposal**: candidate direction(s), with honest availability notes where relevant
   - **Acceptance**: concrete, checkable criteria
   - refs as cmdshift/platform#N (fully qualified, never a bare #N)
4. Verify the issue exists: `gh issue view <number> --json number,title,url`.

Report back in at most ~300 words: issue URL + title (or the existing duplicate), plus
any evidence you could not verify from the finding.
```

## 3. Gate

When the subagent reports, relay the number and URL to the user. The ref (`cmdshift/platform#N`) goes in the CHANGELOG line, commit, or PR of the change that surfaced it; the timeless docs never carry it.
