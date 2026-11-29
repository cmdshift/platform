---
name: writing-bash
description: Writing or editing bash scripts in this repo — the tools/bin promotion pattern, the small-functions-with-named-entrypoint structure, the --help header as source of truth, repo-scope rules, and shell verification. Load when writing or editing any shell script or tools/bin helper.
---

# Writing bash (scripts)

Scope: `tools/bin/*` and any shell scripting this repo needs. Never write outside the repo: no `/tmp`, no `$HOME` scratch. Agent scratch goes in `.agents/temp/` (`temp_prune` lists what's stale and deletes only with `--delete`), plans in `.agents/temp/plans/`, and transient script output only under `.agents/temp/` or `cluster/local/.temp/` (the terraform/`.envrc`-owned dir).

## 1. Structure — small functions, named entrypoint

- The script is a set of **small, single-purpose functions**: one concern per function, named for what it does. No monolithic scripts, no copy-pasted blocks.
- The **entrypoint sits at the bottom**: a function named like the file (e.g. `flux_wait` in `flux_wait`) holding argument parsing and the call sequence only. All logic lives in the functions above it.
- Fail loudly: `set -euo pipefail`, explicit exit codes (0 green / 1 actionable failure / 2 usage), and error messages that say what to do next.
- **`-h`/`--help` answers from the header**: define `help()` (awk-prints the header comment block) and make a leading `-h`/`--help` the entrypoint's first check, exiting 0 before any side effect (no port-forward, no cluster call, no mutating trap). Passthrough wrappers (`rustfs`, `cilium_test`) intercept only the first argument.

## 2. The header is the doc

- **`--help` is the source of truth**: the header block carries usage lines, defaults, exit codes, and the tool's gotchas. Keep it current in the same change as the code.
- **Facts only**: no issue refs, no dates, no history or removed-component stories in the header. Refs go in the commit and the CHANGELOG line.
- **[tools/bin/README.md](../../../tools/bin/README.md) is the index**: one quick-reference row per tool (``| `<name>` | <one-liner> |``). Don't grow per-tool sections there; put the detail in `--help`.

## 3. Script hygiene

- **Bounded waits, never blind polls**: no sleep loops; cap polls and print the pending state + a diagnose hint on timeout (the existing helpers are the pattern).
- **No writes outside the repo**: scripts that cache or snapshot write under `.agents/temp/` or `cluster/local/.temp/`, never `/tmp`.
- Don't re-export `KUBECONFIG`: direnv exports it; tools that ignore it get an explicit `--kubeconfig` flag.
- Prefer the repo's own helpers inside scripts (`kubectl`, `flux`, the `tools/bin` family) over re-deriving plumbing.

## 4. Promotion rule

When a task needs more than a round or two of throwaway plumbing, promote it to a `tools/bin/` script instead of re-deriving it inline. The promotion ships its header (`--help`), its `tools/bin/README.md` index row, and a mention in a skill or AGENTS.md, all in the same change.

## 5. Verification

- `shellcheck tools/bin/<name>`: clean before finishing any script edit.
- Exercise the failure path once (bad args, unreachable target): exit codes and messages are part of the interface.
- **HTTP-error paths need no companion outage**: a tool that curls a companion (mailpit, OpenObserve) gets its non-200 and non-JSON paths exercised through a curl PATH shim, `PATH="$PWD/.agents/temp/cache/<issue>/shim-curl-<flavor>:$PATH" tools/bin/<tool>`, in three flavors: exit 7 (unreachable), non-JSON output (bad answer), and `/healthz` passed through with everything else answered 500 (O2 error paths). The companion itself is never touched.
- `<name> -h` exits 0 and prints the header without touching the cluster (prove it behind a PATH shim of the cluster CLIs when unsure).
- `agent_lint tools/bin/<name>` exits 0: every script needs a `tools/bin/README.md` index row and a mention in a skill or AGENTS.md.
- Comments follow the manifest minimize rules (the `writing-yaml` skill, Comments section): no narration; the why goes in the header's gotchas or the nearest README.
