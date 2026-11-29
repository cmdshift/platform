# datastores-config

Config for the [datastores](../datastores/README.md) group: the namespace ResourceQuota and the operators' Off-mode VPAs.

## datastores-config

### Facts

- **VPAs**: `cloudnative-pg`, `valkey-operator`, `strimzi-cluster-operator`, `opensearch-operator`, all Off mode ([autoscaling](../autoscaling/README.md)).
- **No `healthCheckExprs` yet**: the first datastore CR adds them.

## quotas

### Traps

- **Check the rollout-surge clause on all four quota faces**, not just memory: a surge pod of the largest Deployment must fit requests and limits, CPU and memory. `limits.cpu` alone wedged a strimzi rollout: the operator limits sum 3500m (cnpg 1000 + opensearch 1000 + strimzi 1000 + valkey 500), and a strimzi surge pod's 1000m exceeded a 4-CPU cap, hence `limits.cpu: 5`.
- **A quota-exceeded ReplicaSet does not self-heal when the quota is raised**: annotate the stuck RS to requeue it.

### Sizing

- **`ResourceQuota/compute`**: requests 100m/1000Mi, limits 5/1400Mi, 8 pods.
- **Memory faces** (from the values): requests 512Mi (cnpg 96 + opensearch 61 + strimzi 320 + valkey 35) + a 320Mi strimzi surge = 832Mi ≤ 1000Mi; limits 769Mi (144 + 92 + 480 + 53) + a 480Mi surge = 1249Mi ≤ 1400Mi.
- **CPU face**: limits 3500m + a 1000m strimzi surge = 4500m ≤ 5.
- Re-check every face when the first Kafka CR lands (brokers + entity operator + PVCs).
