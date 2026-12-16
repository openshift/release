package provision

// This file declares the narrow interfaces ("ports") through which the workflow talks to IBM Cloud
// and to the oc binary, and the plain data types that cross them. The workflow never imports an
// SDK; an adapter implements these interfaces. Tests use in-memory fakes.
//
// Contract for implementations:
//   - List* methods return ALL results (the adapter follows pagination).
//   - Errors that are worth retrying (network failure, HTTP 429/5xx, "still provisioning") are
//     wrapped with Transient; everything else is permanent.
//   - A create call rejected because the resource exists returns ErrAlreadyExists (HTTP 409).
//   - Nothing may log credentials.

import "context"

// SSHKey is a PowerVS SSH key record.
type SSHKey struct {
	Name      string
	PublicKey string // "<type> <base64> [comment]"
}

// SSHKeyAPI manages the SSH keys of one PowerVS workspace.
type SSHKeyAPI interface {
	List(ctx context.Context) ([]SSHKey, error)
	Create(ctx context.Context, name, publicKey string) error
}

// VPC is the part of a VPC the workflow needs.
type VPC struct {
	ID   string
	Name string
	CRN  string
}

// Subnet is a VPC subnet.
type Subnet struct {
	ID   string
	Name string
	CIDR string // IPv4 CIDR block
	Zone string // e.g. eu-gb-1
}

// VPCAPI discovers VPCs and their subnets.
type VPCAPI interface {
	ListVPCs(ctx context.Context) ([]VPC, error)
	ListSubnets(ctx context.Context, vpcID string) ([]Subnet, error)
}

// Gateway is a Transit Gateway.
type Gateway struct {
	ID   string
	Name string
}

// Connection is a Transit Gateway connection.
type Connection struct {
	ID        string
	Name      string
	NetworkID string // for a VPC connection: the VPC CRN
}

// TransitGatewayAPI manages Transit Gateways and their connections.
type TransitGatewayAPI interface {
	ListGateways(ctx context.Context) ([]Gateway, error)
	ListConnections(ctx context.Context, gatewayID string) ([]Connection, error)
	CreateVPCConnection(ctx context.Context, gatewayID, name, vpcCRN string) (Connection, error)
}

// LoadBalancer is a VPC load balancer.
type LoadBalancer struct {
	ID                 string
	Name               string
	ProvisioningStatus string   // "active", "create_pending", "failed", ...
	PrivateIPs         []string // in the order the API returns them
}

// Provisioning states of a load balancer (vpc-go-sdk LoadBalancerProvisioningStatus*Const).
const (
	LBStatusActive = "active"
	LBStatusFailed = "failed"
)

// LoadBalancerSpec describes the NLB to create.
type LoadBalancerSpec struct {
	Name      string
	SubnetIDs []string
	Profile   string // e.g. "network-fixed" (not verified, see README)
}

// LoadBalancerAPI manages VPC load balancers.
type LoadBalancerAPI interface {
	List(ctx context.Context) ([]LoadBalancer, error)
	Create(ctx context.Context, spec LoadBalancerSpec) (LoadBalancer, error)
	Get(ctx context.Context, id string) (LoadBalancer, error)
}

// Route actions.
const (
	RouteActionDeliver     = "deliver"
	RouteActionDelegateVPC = "delegate_vpc"
)

// Route is an entry of a VPC routing table.
type Route struct {
	ID          string
	Name        string
	Destination string // CIDR
	Zone        string
	Action      string
	NextHopIP   string // empty unless Action is "deliver"
}

// RouteSpec is a route to create.
type RouteSpec struct {
	Name        string
	Destination string
	Zone        string
	Action      string
	NextHopIP   string
}

// RouteAPI manages routes in the default routing table of a VPC.
type RouteAPI interface {
	DefaultRoutingTableID(ctx context.Context, vpcID string) (string, error)
	ListRoutes(ctx context.Context, vpcID, tableID string) ([]Route, error)
	CreateRoute(ctx context.Context, vpcID, tableID string, spec RouteSpec) error
}

// SecurityGroup identifies a VPC security group.
type SecurityGroup struct {
	ID   string
	Name string
}

// SGRule is a security group rule.
type SGRule struct {
	ID         string
	Direction  string // "inbound" / "outbound"
	Protocol   string // "all", "tcp", ...
	RemoteCIDR string // empty when the remote is not a CIDR block
}

// SGRuleSpec is a rule to create.
type SGRuleSpec struct {
	Direction  string
	Protocol   string
	RemoteCIDR string
}

// SecurityGroupAPI manages security groups of a VPC.
type SecurityGroupAPI interface {
	List(ctx context.Context, vpcID string) ([]SecurityGroup, error)
	ListRules(ctx context.Context, sgID string) ([]SGRule, error)
	CreateRule(ctx context.Context, sgID string, spec SGRuleSpec) error
}

// PVM instance states the workflow acts on (upper case, see the README for what is verified).
const (
	PVMStatusActive  = "ACTIVE"
	PVMStatusBuild   = "BUILD"
	PVMStatusShutoff = "SHUTOFF"
	PVMStatusError   = "ERROR"
)

// PVMInstance is a PowerVS instance.
type PVMInstance struct {
	ID     string
	Name   string
	Status string
}

// PVMInstanceSpec is an instance to create.
type PVMInstanceSpec struct {
	Name        string
	ImageID     string
	NetworkID   string
	KeyName     string
	SysType     string
	ProcType    string
	Memory      float64 // GB
	Processors  float64
	StorageType string
	UserData    string // base64 of the cloud-init / Ignition document
}

// PVMInstanceAPI manages the PVM instances of one PowerVS workspace.
type PVMInstanceAPI interface {
	List(ctx context.Context) ([]PVMInstance, error)
	Create(ctx context.Context, spec PVMInstanceSpec) (PVMInstance, error)
	Get(ctx context.Context, id string) (PVMInstance, error)
	Start(ctx context.Context, id string) error
}

// CommandResult is the outcome of a finished command.
type CommandResult struct {
	Stdout   string
	Stderr   string
	ExitCode int
}

// CommandRunner runs a command. The error is non-nil only when the command could not be run at
// all; a non-zero exit status is reported in CommandResult so callers can tell expected failures
// from genuine ones.
type CommandRunner interface {
	Run(ctx context.Context, name string, args ...string) (CommandResult, error)
}
