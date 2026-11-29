---
name: terraform-churn
description: Reading terraform plans under cluster/local — telling kreuzwerker/docker provider churn (arbitrary ordering, re-serialization) from real changes, and when churn is safe to apply through. Use when a plan shows unexpected replacements, in-place updates, or drift on untouched resources.
---

# Terraform plan churn (docker provider)

Plans against the live cluster routinely show churn from the docker provider's internals (arbitrary ordering, re-serialization), not config drift. The trigger is usually a provider version change, not a manifest edit; the values on both sides are identical.

## Verdict rule

Read the diff, not the action verb: values identical on both sides (or the old side `(known after apply)`) = churn, apply through it. Any meaningful value differing = stop and diagnose.

## Known churn shapes (safe to apply through)

- **`docker_image … must be replaced`** (`pull_triggers` → known after apply): state bookkeeping. The digest is unchanged, and `keep_locally = true` keeps the image and the containers using it in place.
- **`local_sensitive_file.talosconfig must be replaced`** (sensitive content): `talos_client_configuration` re-resolved; it rewrites the `.temp/talosconfig` file and nothing else.
- **`docker_container … has changed`** with identical `networks_advanced` blocks removed and re-added (e.g. `gw_priority = 0` newly serialized): the provider normalizing its own block serialization; an in-place no-op.

## When NOT to apply through it

- A destroy of a container or volume that holds data (registry volume, rustfs, node containers).
- An IP, hostname, or name value actually changing.
- `must be replaced` on a `docker_container` with no intended edit behind it: it restarts the service, so find the cause first.

## Full detail

[runbooks/local/cluster-rebuild.md](../../../runbooks/local/cluster-rebuild.md#terraform-plan-churn)
