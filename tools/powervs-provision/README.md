# powervs-provision (design prototype, not wired into CI)

A standalone Go module that models the PowerVS heterogeneous provisioning workflow of
OPENSHIFTP-678 / MULTIARCH-6023 (PR #90571) as small, independently testable steps behind
interfaces. **Nothing under `ci-operator/` references it.** The active CI path is still the Bash +
Terraform step in `ci-operator/step-registry/upi/install/heterogeneous/powervs/`.

It exists so that Paul can judge the "Go instead of Bash" direction against concrete code. It makes
no IBM Cloud call, needs no credentials and ships no SDK adapter (see below).

## Layout

| File | Content |
| --- | --- |
| `provision/api.go` | The ports: `SSHKeyAPI`, `VPCAPI`, `TransitGatewayAPI`, `LoadBalancerAPI`, `RouteAPI`, `SecurityGroupAPI`, `PVMInstanceAPI`, `CommandRunner` and their data types |
| `provision/workflow.go` | `Config` (explicit input, validated), `Deps`, `Provisioner.Run` (the nine steps) |
| `provision/steps_network.go` | Steps 1 to 6: SSH key, VPC discovery, TGW attachment, NLB, routes, security group rule |
| `provision/steps_instances.go` | Steps 7 to 9: PVM instances, start, certificate approval |
| `provision/ignition.go` | Cloud-init user data carrying the Ignition config (port of upstream `templates/worker.ign`) |
| `provision/retry.go`, `errors.go` | Retry/poll policy with an injectable sleep, sentinel errors, `Transient` marker |
| `provision/*_test.go` | Fakes for every port and about 90 tests |

## The nine steps

Each is an exported method of `Provisioner` and can be run alone. `Run` executes them in order and
stops at the first failure, naming the step (`step 6/9 security-group: ...`).

1. `EnsureSSHKey`: reuse a workspace key whose key material (type + base64, comment ignored) equals
   the configured public key; with several, the first sorted name; create only when there is none.
   A name clash with different key material is `ErrConflict`, never overwritten.
2. `FindVPC`: the one VPC named `<cluster>-*` (none: `ErrNotFound`, several: `ErrAmbiguous`).
3. `AttachTransitGateway`: gateway by exact name (`<workspace>-tg` by default); an existing
   connection (same VPC CRN or name `<vpc>-vpc`) is reused; a create that loses a race
   (`ErrAlreadyExists`) re-reads and reuses the winner.
4. `EnsureNLB`: find by name or create, poll until `provisioning_status == active`
   (`failed` is fatal at once), return the **first** private IP in API order.
5. `EnsureRoutes`: in the default routing table, `0.0.0.0/0 -> first NLB IP` (`deliver`, one per
   zone that has a subnet) and one `delegate_vpc` route per subnet CIDR. Routes are keyed by
   (destination, zone); identical ones are kept, a different one is `ErrConflict` and is not replaced.
6. `EnsureSecurityGroupRule`: inbound, protocol `all`, remote = the PowerVS machine CIDR, in
   `<infra-id>-sg-cluster-wide`; an existing identical rule is kept.
7. `EnsureInstances`: `<cluster>-worker-<i>`; missing ones are created with
   `UserData = base64(Ignition)`, existing ones are kept.
8. `StartInstances`: `ACTIVE` untouched, `SHUTOFF` started once, `BUILD` polled, `ERROR` fatal.
9. `ApproveCertificates`: until every worker is a Ready node, approve the CSRs that have no condition
   with `oc adm certificate approve`. Expected failures (API server unreachable on `get`;
   NotFound / already approved on `approve`) are retried; any other `oc` failure, unparsable output
   or exhaustion of the poll is returned with the oc message. No blanket suppression.

## What this does not contain

* No bastion discovery, no pvsadm, no DHCP server or network deletion (a test greps the sources).
* The workspace name is an input. The CI step derives it from `LEASED_RESOURCE`.
* **No SDK adapters.** The interfaces are what an adapter must implement; see the next section.

## SDK investigation

Looked up offline in the module cache (`go get ...@latest` in a scratch module, then reading the
sources). Versions: `github.com/IBM/vpc-go-sdk v0.93.0`, `github.com/IBM/networking-go-sdk v0.57.0`,
`github.com/IBM-Cloud/power-go-client v1.18.0`.

**Present in the SDK source (signature read, behaviour NOT exercised against the real service):**

| Port | SDK call |
| --- | --- |
| `VPCAPI` | `vpcv1.ListVpcs`, `ListSubnets` (options `Start`, `Limit`: paginated) |
| `TransitGatewayAPI` | `transitgatewayapisv1.ListTransitGateways`, `ListTransitGatewayConnections`, `CreateTransitGatewayConnection` (`NetworkType`, `NetworkID`, `Name`) |
| `LoadBalancerAPI` | `vpcv1.ListLoadBalancers`, `CreateLoadBalancer` (`IsPublic`, `Subnets`, `Profile`, `Name`), `GetLoadBalancer`; `LoadBalancer.PrivateIps`, `ProvisioningStatus` (`active`, `create_pending`, `failed`, ...) |
| `RouteAPI` | `ListVPCRoutingTables`, `ListVPCRoutingTableRoutes`, `CreateVPCRoutingTableRoute` (`Destination`, `Zone`, `Action` = `deliver` / `delegate_vpc`, `NextHop`) |
| `SecurityGroupAPI` | `ListSecurityGroups`, `ListSecurityGroupRules`, `CreateSecurityGroupRule` (rule prototype `SecurityGroupRulePrototypeSecurityGroupRuleProtocolAll` / `...Tcpudp`) |
| `SSHKeyAPI` | `power-go-client/clients/instance`: `IBMPIKeyClient.GetAll`, `Create` (`models.SSHKey{Name, SSHKey}`) |
| `PVMInstanceAPI` | `IBMPIInstanceClient.GetAll`, `Create` (`models.PVMInstanceCreate`: `ServerName`, `ImageID`, `KeyPairName`, `Networks`, `ProcType`, `Processors`, `Memory`, `SysType`, `StorageType`, `UserData`), `Get`, `Action` (`models.PVMInstanceAction`, enum includes `start`) |

**Not verified, must be confirmed before an adapter or the workflow is trusted (nothing here was
called):**

* NLB: whether the `network-fixed` profile name is right, whether a private NLB or `route_mode` is
  wanted, which subnet should host it, and whether `private_ips` is populated and ordered stably once
  `provisioning_status` is `active`. "First IP" is only as stable as the API order, so `EnsureRoutes`
  accepts an existing default route that points at any private IP of the NLB.
* Routes: that a `deliver` route with the NLB IP as next hop is accepted for `0.0.0.0/0`, and that a
  `delegate_vpc` route per subnet is what keeps intra-VPC traffic off the default route. The route
  names are not validated against the service's naming rules.
* Security group: the rule shape (inbound, all protocols, CIDR remote). The group name
  `<infra-id>-sg-cluster-wide` is taken from `workers-rhel-ibmcloud-provision`; deriving the infra id
  by trimming `-vpc` from the VPC name is an assumption.
* PowerVS: that `UserData` takes the base64 document (upstream `main.tf` does
  `pi_user_data = base64encode(...)`), the exact status strings (`ACTIVE`, `SHUTOFF`, `BUILD`,
  `ERROR`), the state a newly created instance is in, and whether a freshly created instance has to be
  started at all. Upstream sets `pi_health_status = "WARNING"`, which hints that `ACTIVE` can coexist
  with a degraded health state.
* TGW: whether a connection name is unique per gateway (the port treats "same CRN or same name" as
  already attached), and paging of `ListTransitGatewayConnections` (the adapter must follow `Next`).
* IAM authentication, token refresh and region/endpoint selection are adapter concerns that are not
  modelled here.
* The Ignition is a port of upstream `templates/worker.ign` as of the investigation. Upstream
  Terraform remains the reference; keeping a Go copy in sync is a maintenance cost.

## Why it is not wired into CI

* Step-registry steps are shell commands that run in a container image. They cannot import a Go
  module from this repository; a Go step needs a built image and a promotion path, neither of which
  exists for this tool.
* There are no adapters, so it cannot talk to IBM Cloud at all.
* The Bash/Terraform path was kept working for PR #90571; replacing it needs the decisions listed in
  the report.

## Running the checks

```
cd tools/powervs-provision
gofmt -l .
go vet ./...
go test -count=1 -cover ./...
golangci-lint run ./...
```
