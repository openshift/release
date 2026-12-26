package provision

import (
	"context"
	"fmt"
	"io"
	"log/slog"
	"net/netip"
	"strings"
	"time"
)

// Config is the explicit input of the workflow. Every value is supplied by the caller; the workspace
// name is derived from LEASED_RESOURCE by the CI step and nothing is looked up from other machines.
type Config struct {
	// Workspace is the name of the PowerVS workspace, e.g. multi-arch-x-px-lon06-1.
	Workspace string
	// ClusterName is the cluster (install-config metadata.name); the cluster VPC name starts with it.
	ClusterName string
	// TransitGatewayName defaults to Workspace + "-tg".
	TransitGatewayName string
	// PowerVSCIDR is the machine CIDR of the PowerVS private subnet.
	PowerVSCIDR string
	// SSHKeyName is the name used when a key has to be created (default "cicd-key").
	SSHKeyName string
	// SSHPublicKey is the public key that must be installed on the workers.
	SSHPublicKey string
	// NLBName defaults to ClusterName + "-powervs-nlb".
	NLBName string
	// NLBSubnetName names the VPC subnet that hosts the NLB. It may be empty when the VPC has
	// exactly one subnet.
	NLBSubnetName string
	// NLBProfile is the load balancer profile (default "network-fixed").
	NLBProfile string
	// Workers describes the instances to create.
	Workers WorkerSpec
}

// WorkerSpec describes the PowerVS workers.
type WorkerSpec struct {
	Count       int
	ImageID     string
	NetworkID   string
	SysType     string
	ProcType    string
	Memory      float64
	Processors  float64
	StorageType string
}

// withDefaults returns a copy of c with the defaults applied.
func (c Config) withDefaults() Config {
	if c.TransitGatewayName == "" {
		c.TransitGatewayName = c.Workspace + "-tg"
	}
	if c.SSHKeyName == "" {
		c.SSHKeyName = "cicd-key"
	}
	if c.NLBName == "" {
		c.NLBName = c.ClusterName + "-powervs-nlb"
	}
	if c.NLBProfile == "" {
		c.NLBProfile = "network-fixed"
	}
	if c.Workers.StorageType == "" {
		c.Workers.StorageType = "tier0"
	}
	return c
}

// Validate reports every problem of the configuration (wrapping ErrInvalidInput).
func (c Config) Validate() error {
	var problems []string
	need := func(name, v string) {
		if strings.TrimSpace(v) == "" {
			problems = append(problems, name+" is required")
		}
	}
	need("Workspace", c.Workspace)
	need("ClusterName", c.ClusterName)
	need("SSHPublicKey", c.SSHPublicKey)
	need("Workers.ImageID", c.Workers.ImageID)
	need("Workers.NetworkID", c.Workers.NetworkID)
	need("Workers.SysType", c.Workers.SysType)
	need("Workers.ProcType", c.Workers.ProcType)
	if c.Workers.Count < 1 {
		problems = append(problems, "Workers.Count must be at least 1")
	}
	if c.Workers.Memory <= 0 || c.Workers.Processors <= 0 {
		problems = append(problems, "Workers.Memory and Workers.Processors must be positive")
	}
	if p, err := netip.ParsePrefix(c.PowerVSCIDR); err != nil || !p.Addr().Is4() {
		problems = append(problems, "PowerVSCIDR must be an IPv4 CIDR, got "+fmt.Sprintf("%q", c.PowerVSCIDR))
	}
	if len(problems) > 0 {
		return fmt.Errorf("%w: %s", ErrInvalidInput, strings.Join(problems, "; "))
	}
	return nil
}

// Deps are the collaborators of the workflow.
type Deps struct {
	SSHKeys   SSHKeyAPI
	VPCs      VPCAPI
	Transit   TransitGatewayAPI
	LBs       LoadBalancerAPI
	Routes    RouteAPI
	SGs       SecurityGroupAPI
	Instances PVMInstanceAPI
	Runner    CommandRunner

	// Retry applies to individual API calls, Poll to waiting for asynchronous state changes.
	Retry RetryPolicy
	Poll  RetryPolicy
	// CSRPoll bounds the certificate approval loop.
	CSRPoll RetryPolicy

	Log *slog.Logger
}

// Provisioner runs the steps. Every step is an exported method that can be run on its own.
type Provisioner struct {
	cfg  Config
	deps Deps
	log  *slog.Logger
}

// New validates the configuration and returns a Provisioner.
func New(cfg Config, deps Deps) (*Provisioner, error) {
	cfg = cfg.withDefaults()
	if err := cfg.Validate(); err != nil {
		return nil, err
	}
	if deps.Retry.MaxAttempts == 0 {
		deps.Retry = DefaultAPIRetry()
	}
	if deps.Poll.MaxAttempts == 0 {
		deps.Poll = DefaultPoll()
	}
	if deps.CSRPoll.MaxAttempts == 0 {
		deps.CSRPoll = RetryPolicy{MaxAttempts: 60, InitialDelay: 30 * time.Second, MaxDelay: 30 * time.Second}
	}
	log := deps.Log
	if log == nil {
		log = slog.New(slog.NewTextHandler(io.Discard, nil))
	}
	return &Provisioner{cfg: cfg, deps: deps, log: log}, nil
}

// Result is what a complete run produced.
type Result struct {
	SSHKeyName  string
	VPC         VPC
	Connection  Connection
	NLB         LoadBalancer
	NextHopIP   string
	SecurityGrp SecurityGroup
	Instances   []PVMInstance
}

// Run executes the nine steps in order and stops at the first failure. Re-running after a failure
// or after success is safe: every step first looks for what it would create.
func (p *Provisioner) Run(ctx context.Context) (*Result, error) {
	res := &Result{}
	steps := []struct {
		name string
		run  func(context.Context) error
	}{
		{"ssh-key", func(ctx context.Context) (err error) { res.SSHKeyName, err = p.EnsureSSHKey(ctx); return }},
		{"vpc-discovery", func(ctx context.Context) (err error) { res.VPC, err = p.FindVPC(ctx); return }},
		{"transit-gateway", func(ctx context.Context) (err error) {
			res.Connection, err = p.AttachTransitGateway(ctx, res.VPC)
			return
		}},
		{"nlb", func(ctx context.Context) (err error) { res.NLB, res.NextHopIP, err = p.EnsureNLB(ctx, res.VPC); return }},
		{"routes", func(ctx context.Context) error { return p.EnsureRoutes(ctx, res.VPC, res.NLB, res.NextHopIP) }},
		{"security-group", func(ctx context.Context) (err error) {
			res.SecurityGrp, err = p.EnsureSecurityGroupRule(ctx, res.VPC)
			return
		}},
		{"pvm-instances", func(ctx context.Context) (err error) {
			res.Instances, err = p.EnsureInstances(ctx, res.SSHKeyName)
			return
		}},
		{"start-instances", func(ctx context.Context) (err error) {
			res.Instances, err = p.StartInstances(ctx, res.Instances)
			return
		}},
		{"approve-certificates", func(ctx context.Context) error { return p.ApproveCertificates(ctx, res.Instances) }},
	}
	for i, s := range steps {
		p.log.Info("step started", "step", s.name, "n", i+1, "of", len(steps))
		if err := s.run(ctx); err != nil {
			return res, fmt.Errorf("step %d/%d %s: %w", i+1, len(steps), s.name, err)
		}
		p.log.Info("step finished", "step", s.name)
	}
	return res, nil
}

// retryValue runs op under pol and returns its value.
func retryValue[T any](ctx context.Context, pol RetryPolicy, op func() (T, error)) (T, error) {
	var out T
	err := pol.Do(ctx, func() error {
		v, err := op()
		if err != nil {
			return err
		}
		out = v
		return nil
	})
	return out, err
}
