# auth

The cluster's OIDC identity provider: a rauthy companion at `auth.cloud.test`. Everything authenticates through it: kube-apiserver OIDC (public client `kubernetes`), oauth2-proxy-fronted apps, and the O2/hubble UIs through the `oauth2-proxy` client.

## auth

### Traps

- **The config parser is strict.** `templates/rauthy.tftpl.toml`, rendered and uploaded to `/app/config.toml` on create, panics on unknown keys. Verify every field against the rauthy reference config before adding one.
- **`pub_url` + `proxy_mode` + `trusted_proxies` are load-bearing.** TLS terminates at the load LB, so rauthy runs `proxy_mode = true` with `trusted_proxies` set to the LB's `local_cidr`; the issuer then renders `https://auth.cloud.test` even though its listener is plain HTTP.
- **A recreate wipes and re-seeds.** Storage is embedded Hiqlite in the container layer, and the bootstrap JSON in `files/bootstrap/` seeds only on container create, so a terraform recreate replaces all user/group/client data with the files.
- **`users.json` must not use `admin@localhost`.** That is rauthy's bootstrap default admin, and a fixture with the same email collides on the `users.email` UNIQUE constraint. The admin fixture is `admin@cloud.test`.
- **The `oauth2-proxy` client secret must match** the `secrets` module's oauth2-proxy payload byte-for-byte (≥64 chars, `[a-zA-Z0-9]` only). Its redirect URIs must list every oauth2-proxy-fronted UI.
- **Secret shapes**: `encryption_key` must be exactly 32 bytes, base64-encoded (`random_bytes`-derived in `locals.tf`); `cluster_secret_raft`/`cluster_secret_api` are the Hiqlite cluster secrets (≥16 chars, and they must differ).

### Facts

- **Container**: `ghcr.io/sebadob/rauthy` (`auth/data.tf`), `10.0.128.6:8080` behind the LB.
- **Embedded storage, not an in-cluster database**: a companion depending on the cluster's own DB would invert the bootstrap order.
- **`files/bootstrap/`**: `users.json` (OIDC fixture identities), `groups.json` (mapped to RBAC by the `access/` manifest group), `clients.json` (the `kubernetes` public client and the `oauth2-proxy` confidential client).
- All credentials are lab-tier locals, the same trust level as the other companions.

### Sizing

- **Memory 256Mi**, a start-then-audit value for a Rust/Hiqlite single worker (observed ~46MiB settled after bootstrap). Re-audit if login flows ever OOM.
