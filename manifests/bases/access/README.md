# access

Human-facing admin ingress: one oauth2-proxy per protected app behind Gateway-API HTTPRoutes on `*.local.test` subdomains, with Rauthy (`auth.cloud.test`, [auth README](../../../cluster/local/auth/README.md)) as the OIDC issuer. The group also carries the RBAC group bindings (OIDC `groups` claim → RBAC).

## access

### Traps

- **The gateway L7LB checks its own egress policy at the matched-route → upstream step**: without the `allow-ingress-proxy-egress` CCNP (`reserved:ingress` endpoint → `cluster` + `host` egress), every Gateway-routed request gets cilium-Envoy's 403 "Access denied", even with a correct backend CNP and direct `pod:4180` curls returning 302 (cilium/cilium#47617, cilium/cilium#43519).
- **Proxy-pod ingress is `fromEntities: [ingress, host]` with no `toPorts`**: restricting to 4180 denied the frontend check itself. CRD entity names are `ingress`/`host`, not `reserved:ingress` (the identity-label form; dry-run catches it).
- **Upstream egress enforces post-DNAT targetPorts, not service ports**: hubble-ui is `svc:80 → targetPort 8081`, so the CNP allows 8081 or the dial times out (502). openobserve matches (5080 == 5080).
- **Kustomization timing**: `access` runs `wait: true`, `timeout: 3m`, `retryInterval: 5s`. A health-check timeout shorter than the HelmRelease installs fails the first apply, and every retry waits out the full timeout; widen it before adding releases.
- **Keep non-admin services off `local.test` entirely**: the host-scoped cookie rule (`## oauth2-proxy`) only contains the credential if no third-party host shares the admin domain.

### Facts

- **Flow**: browser → `load` LB `:443` (TCP passthrough) → Gateway `local-test` (namespace `default`, listener `https-wildcard`, cilium, TLS terminate) → HTTPRoute `<app>-auth` (namespace `access`) → oauth2-proxy `:4180` → upstream (`hubble-ui.kube-system.svc:80`, `openobserve.observability.svc:5080`).
- **Subdomains, not path prefixes**: hubble-ui has no base-path support.
- **Dependencies**: `namespaces`, `sources`, `secrets-config`, `networking-config` (CNPs, ReferenceGrant), `policies`, `security-config`.

## auth-routes

### Facts

- `auth-routes.httproute.yaml`: `hubble-auth` (`hubble.local.test`) and `openobserve-auth` (`openobserve.local.test`), PathPrefix `/`, parented to `local-test`/`https-wildcard`. backendRefs use `<release>-oauth2-proxy` port 4180, because the chart suffixes the release name onto every object.

## group-bindings

### Facts

- `group-bindings.role-binding.yaml`: ClusterRoleBinding `platform-admin` (group `platform-admin` → `cluster-admin`) and RoleBinding `platform-view` in `default` (group `platform-view` → `view`). Group names come from Rauthy's `groups` claim.
- **Verified chain**: kubelogin as `admin` lists nodes via `platform-admin` → `cluster-admin`; the viewer gets Forbidden on `get secrets` and is allowed `get pods`.

### Ops

- The browser's Rauthy session decides which identity the silent code flow completes as, and kubelogin caches per issuer + client: delete `~/.kube/cache/oidc-login/` between identities.

## oauth2-proxy

### Traps

- **One proxy per app**: legacy-config oauth2-proxy selects its upstream by path, not Host, so one instance can't fan out across subdomains. Releases: `hubble-auth-proxy`, `openobserve-auth-proxy`.
- **Cookies are host-scoped** (`cookie_domains = ["<app>.local.test"]`): the proxy cookie is a bearer credential for every admin app. With `Domain=.local.test`, any host under the domain (a future third-party `app.local.test`) receives it from admins browsing as end users and could replay it; HttpOnly/Secure don't stop server-side capture, and SameSite can't, since all `*.local.test` hosts are one site. Cross-app SSO rides the Rauthy session instead (`AUTH_SESSION_ID`, host-scoped to `auth.cloud.test`): a second app gets a transparent 302 through the IdP, no prompt.
- **Distinct cookie names**: hubble's `_oauth2_proxy`, openobserve's `_oauth2_proxy_o2`. Both proxies share one cookie secret, so a cookie from either validates at either.
- **`openobserve-auth-proxy` is a cookie gate only**: `pass_authorization_header`, `pass_access_token`, `set_authorization_header`, `set_xauthrequest` are all false. O2's own session guards its API, and O2 trusting forwarded identity headers is an unvalidated path. Rule: pass identity headers only to an upstream with a documented, hardened trusted-proxy mode. A header-trusting upstream accepts a fabricated `X-Forwarded-Email` on any direct pod call (`auto_sign_up` minted phantom users); `X-Auth-Request-*` headers ride only the auth flow.
- **Stale sessions survive an IdP swap**: the cookie secret is stable, the whole session lives in the cookie, and refresh is disabled, so an old cookie validates after the issuer changes. On any IdP migration rotate the cookie secret (invalidates every session); clearing the `*.local.test` cookies is the per-browser equivalent.
- **Flags**: IdP trust is `--provider-ca-file /etc/platform-ca/ca.crt` + `--use-system-trust-store` (the legacy keys for the alpha-config `caFiles` API), never `--ssl-cert-file` (the proxy's own server cert). Kill the chart's default `--https-address=0.0.0.0:4443` with `extraArgs.https-address: ""` (last flag wins; TLS terminates at the Gateway).

### Facts

- **Chart** `oauth2-proxy` (~70KB, far under the 1MB release-secret cap); the image `quay.io/oauth2-proxy/oauth2-proxy` pulls through the `quay` registry_map entry.
- **Values** (`clusters/local/access/*-auth-proxy-values.yaml`): `config.existingSecret` mode mints no chart Secret, and the `clientSecret`/`cookieSecret` placeholders only satisfy `requiredSecretKeys`. Everything env- or flag-driven lives in `extraArgs`. `oidc_issuer_url` keeps its trailing slash (load-bearing for the Rauthy issuer). PKCE `code-challenge-method: S256`. Session storage is the cookie; default expiry 168h.

## oauth2-proxy rauthy-client

### Traps

- **Bootstrap JSON is first-boot only**: Rauthy seeds clients/users/groups only on container create, so after editing `cluster/local/auth/files/bootstrap/` run `terraform apply -target=module.auth` (it wipes and re-seeds).
- **Users need `email_verified: true`** in `users.json`, or oauth2-proxy rejects the id_token ("email in id_token … isn't verified").
- **Client secrets**: ≥64 chars, `[a-zA-Z0-9]` only; hyphens pass bootstrap, then brick every token request.
- **`groups` must be in the client's `default_scopes`** for the claim to ride tokens; token algs are pinned `RS256` per client (Rauthy defaults to EdDSA, which the kube-apiserver can't validate); group `id`s aren't settable in `groups.json` (reference groups by `name` in `users.json`).

### Facts

- The `oauth2-proxy` client is confidential with PKCE S256 (`challenges: ["S256"]`, mirrored by the `kubernetes` client). One redirect URI per protected app (hubble, openobserve), no wildcards.
- Verified by decode: `groups` and `preferred_username` ride both access and id tokens. App flow: unauthenticated GET → 302 to Rauthy → callback → 200; the second app is 200 on the same jar via the Rauthy session.

## oauth2-proxy-secrets

### Traps

- **The webhook secrets provider serves whole JSON docs**: `remoteRef.property` projection doesn't work, and per-key `data` entries against a multi-key doc deliver the entire envelope as each value (the cookie_secret "64 bytes" crash). Use `dataFrom.extract` only.

### Facts

- **One server path = one secret**: `access/oauth2-proxy-credentials` (client-id, client-secret, cookie-secret in one doc, the chart's `existingSecret` contract) and `access/platform-root-ca`, both single-extract ExternalSecrets.

## vertical-pod-autoscalers

### Facts

- One per proxy (`<release>-oauth2-proxy`), both `updateMode: "Off"`. Policy: [autoscaling README](../autoscaling/README.md).
