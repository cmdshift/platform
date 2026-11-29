# sources

The shared HelmRepository and GitRepository pins, one per upstream source. The files live in `manifests/sources/`, which is not a flux build dir; the `sources` overlay (`clusters/local/sources/`) points at `../../../sources`.

## sources

### Traps

- **CRD-carrying GitRepositories move in lockstep with their charts**: the `cloudnative-pg-crds` tag follows the cloudnative-pg chart's appVersion ([crds](../crds/README.md)), and the `local-path-provisioner` tag is the chart source for the storage group's HelmRelease (chart path `./deploy/chart/local-path-provisioner`), whose `version` must match the chart at that tag.
- **OCI chart versions match the tag exactly**: `strimzi` is an OCI HelmRepository (`type: oci`, `url: oci://quay.io/strimzi-helm`). The HelmRelease's `spec.chart` name is appended to the URL as the OCI repository path, and OCI has no index to resolve version constraints.

### Facts

- **Public repos**: no source carries a `secretRef`.
