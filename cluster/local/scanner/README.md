# scanner

The trivy scanner service: `angos scanner trivy` answers the registry's scan jobs with SARIF reports, stored as OCI referrers beside the scanned image.

## scanner

### Traps

- **The engine comes from a volume, not the image.** The `-trivy` image variants stop at angos 1.9.2; the plain angos image execs trivy from `PATH` (`failed to run: No such file or directory` = engine missing). `null_resource.scanner_engine` copies the binary from the pinned `aquasec/trivy` image into the `platform-scanner-engine` volume (one-shot, re-run on every trivy digest change; kreuzwerker can't express docker image mounts). It mounts at `/opt/scanner` with `PATH=/opt/scanner:/opt/scanner/usr/local/bin`.
- **The angos pin moves in lockstep with `registry/data.tf`**: same release line, because the scan API isn't guaranteed stable across mismatched versions.
- **The token must match the registry's.** `random_password.scan_token` is generated here and consumed by the registry module through the `scan_token` output; the registry sends it with every scan request, so the two modules move together.

### Facts

- **Endpoint**: `scanner.cloud.test` (`10.0.128.7:8766`, behind the LB), image `project-angos/angos` (`scanner/data.tf`), config `templates/config.tftpl.toml`.
- It pulls scan targets back through `registry.cloud.test` via the LB, and it is dual-attached to the bridge network for upstream internet (trivy downloads its own vuln DB).
- **Cache volume**: `platform-scanner-cache`, mounted at `/tmp` with `XDG_CACHE_HOME=/tmp`, holds the trivy DB (`nobody`-owned, no chown needed), so only the first scan downloads it.
- Trivy scans one image at a time whatever the concurrency setting. Scan policies (landing scans + a 7-day refresh rule) live in the registry config ([registry/README.md](../registry/README.md) `## scanning`).

### Sizing

- **Memory 768Mi**, a start-then-audit value covering the trivy DB + scan working set. Audit before bumping or shrinking.
