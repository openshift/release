# build05 Karpenter configuration

NodePools reference per-workload `EC2NodeClass` objects sized to match MachineSets:

| NodePool   | EC2NodeClass | volumeSize |
|------------|--------------|------------|
| build      | builds       | 500Gi      |
| tests      | tests        | 400Gi      |
| longtests  | longtests    | 300Gi      |
| prowjobs   | prowjobs     | 100Gi      |
| default    | default      | 100Gi      |

`EC2NodeClass` objects (AMI/subnet/profile/userdata) stay cluster-local and are not checked in.
