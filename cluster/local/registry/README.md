# registry

The angos pull-through image cache. Sections: `## registry` (cache, volume, push identity), `## scanning` (scan policies, maintenance).

## registry

### Traps

- **The argon2 params must stay pinned.** The images module pushes as `platform` with a provider-generated hash (`password_argon2.registry_password`, `m=19456,t=2,p=1`, ~19 MiB per verification). angos verifies Basic auth on every request, including a dummy verification for unknown users, so the provider default (`m=2097120`, 2 GiB per verification) OOM-kills the 1Gi container on the first authenticated request of every push.
- **The hash regenerates only on create.** A `memory`/`iterations`/`thread` change updates state in place and keeps the old hash. After any param change run `terraform taint module.registry.password_argon2.registry_password`.
- **The volume must be chowned to 65534.** A fresh docker volume is `root:root`, and angos runs as uid 65534, so its first write fails EACCES. `null_resource.registry_volume` chowns `platform-registry-data` on create (busybox one-shot). If the registry 500s on write after a volume recreate, check that it ran.

### Facts

- **Endpoint**: `registry.cloud.test` (`10.0.128.4:8000`, behind the LB), image `project-angos/angos` (`registry/data.tf`), 1Gi. Blobs cache in the `platform-registry-data` volume, which survives destroys; every image the cluster pulls lands there.
- **Upstreams** (`registry_map` in `locals.tf`): docker.io, gcr.io, public.ecr.aws, ghcr.io, registry.k8s.io, quay.io, mcr.microsoft.com, us-docker.pkg.dev, reg.kyverno.io. Adding an upstream is one `registry_map` entry; node config never changes.
- **Resolution**: the node containerd wildcard mirror (`nodes/templates/registry-mirror-config.tftpl.yaml`) keeps the original `/v2/` path and appends the upstream host as `?ns=`. Each `[repository."${path}"]` block's `namespace` ties a path spelling to its upstream (`docker.io/library/...` → `registry-1.docker.io`). The `default = "allow"` access policy keeps anonymous pulls open.
- **Push**: `platform/*` images are built and pushed by the images module ([cluster/local/README.md](../README.md) `## images`).

## scanning

### Traps

- **Scan config is a policy table.** Each mirror repo and `platform` opt in with `[repository."x".scan]`, `default = "skip"` plus the rule `image.scanned_at < now() - days(7)` (`templates/config.tftpl.toml`). A bare `scan = true` refuses to parse at startup. Never set `default = "scan"` with no rules: `angos reconcile scan` then sweeps the whole store.
- **The angos pin moves in lockstep with `scanner/data.tf`**: same release line, because the scan API isn't guaranteed stable across mismatched versions.
- **Referrers attach to the platform child manifest digest** (the index entry the pulling client resolved), not the tag's index digest. Query the referrers API against the child manifest.

### Facts

- A new image has `scanned_at = 0`, so it scans as it lands (push or cache-miss store). A report younger than 7 days skips, so a manual `angos reconcile scan` refreshes only stale reports; there is no scheduled runner.
- The registry POSTs each scan job, with the shared token, to `scanner.cloud.test`. SARIF reports come back as OCI referrers (`application/sarif+json`, visible through the referrers API and the angos UI Vulnerabilities tab). Scanner mechanics: [scanner/README.md](../scanner/README.md).

### Ops

- **After any angos version bump**, run one-shot `angos prune` and `angos scrub` against the volume with the live config mounted. Prune clears legacy blob-index entries and stale top-level namespaces; scrub reclaims the bytes behind deleted content and clears dead-lettered scan jobs under `_jobs/failed/scan/`.
