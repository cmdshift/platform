# bootstrap

The second terraform root (`just bootstrap apply`). It installs what must exist before flux can take over (cilium and flux), plus the fresh-install twins of the Bucket and root Kustomization that the pipeline's own `flux-config` group force-adopts on its first reconcile.

## bootstrap

### Traps

- **It is one-way by design.** Every resource carries `lifecycle { prevent_destroy = true }`, so `just bootstrap destroy` always fails: destroying the bootstrap state would orphan the live flux/cilium releases the reconciled tree owns. A rebuild destroys the cluster root underneath and re-applies bootstrap onto the fresh cluster.
- **Never delete the on-cluster Bucket or root Kustomization.** The tree reconciles from them.
- **The twin's `path` must match the tree.** `main.tf` sets `path = "./manifests/clusters/local"`, which must equal `spec.path` of the root Kustomization CR in `manifests/clusters/local/flux-config/local.kustomization.yaml`. They move together on any tree restructure.
- **`cilium_chart_version` must match the networking HelmRelease's chart pin**, or adoption drifts the live release.

### Facts

- **Sequence**: `just cluster apply` (nodes, companions, kubeconfig), then `just bootstrap apply`. The apply self-gates on a kube-apiserver readiness poll (`data.http.kube_apiserver`; the first 401 means it's serving, and nodes Ready ≠ API serving), so no manual wait sits between the two.
- **Cilium**: the helm release is the minimal boot twin of the full HelmRelease in `manifests/bases/networking/`. It boots with no L7 consumers (no envoy DaemonSet), and hubble relay/UI stay disabled; the flux-managed install enables them on the first reconcile and takes ownership of the live release.
- **Flux installs itself**:
  1. The `flux2` helm release installs the controllers into `flux-system` with `wait_for_jobs`, so the post-install hooks finish before terraform exits.
  2. Its `extraObjects` (helm `post-install` hooks) create the Bucket source `main` (the rustfs flux bucket, with the bucket credentials secret) and the root Kustomization `local` (path `./manifests/clusters/local`).
  3. The root reconciles `manifests/clusters/local`, whose `flux-config` group declares the same two objects. The first reconcile force-adopts them (kustomize-controller takes over their spec), and the helm-created objects become redundant but harmless twins.
- **Inputs**: `flux_chart_version` (the flux2 chart pin) and `cilium_chart_version`. `data.terraform_remote_state.main` reads the cluster root's `bootstrap` output (kube client config + flux bucket credentials) from the sibling `terraform.tfstate`.
