# manifests/clusters/local

The local cluster's overlay: one `<group>.yaml` flux Kustomization CR and one `<group>/` overlay dir per group, the root `kustomization.yaml` (the CRs in dependency order), and `flux-config/` (the root `Kustomization/local` and `Bucket/main`). Layout and cross-cutting conventions: [manifests/README.md](../../README.md).

- **Group decisions**: `manifests/bases/<group>/README.md`, one home per group even where the values live in `clusters/local/<group>/`. Index: `## Dependency order` in [manifests/README.md](../../README.md).
- **Local-only settings**: the `# remove in the cloud` / `# true in the cloud` markers at the value, explained in the group READMEs. Cloud-side actions: [manifests/clusters/cloud/notes.md](../cloud/notes.md).
- **Dated changes**: [CHANGELOG.md](../../../CHANGELOG.md). **Procedures and lessons**: [runbooks/local/](../../../runbooks/local/) and the skills in `.agents/skills/`.
- New learnings go where AGENTS.md → Docs map says: timeless facts into the matching README, dated one-liners into the CHANGELOG.
