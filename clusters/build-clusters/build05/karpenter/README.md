# build05 Karpenter configuration

NodePools and EC2NodeClasses are GitOps-managed except `EC2NodeClass.spec.userData`.

| NodePool   | EC2NodeClass | volumeSize |
|------------|--------------|------------|
| build      | builds       | 500Gi      |
| tests      | tests        | 400Gi      |
| longtests  | longtests    | 300Gi      |
| prowjobs   | prowjobs     | 100Gi      |
| default    | default      | 100Gi      |

## userData

Argo `ignoreDifferences` ignores `.spec.userData` so sync never clears ignition.

Set/refresh it on-cluster from the MCO-managed secret (do not commit userData):

```bash
UD=$(oc -n openshift-machine-api extract secret/worker-user-data-managed --keys=userData --to=-)
for c in builds tests longtests prowjobs default; do
  oc patch ec2nodeclass "$c" --type=merge -p "$(jq -n --arg ud "$UD" '{spec:{userData:$ud}}')"
done
```

After changing userData or volume size, recycle NodeClaims so new nodes pick up the launch config.
