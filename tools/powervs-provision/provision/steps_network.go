package provision

import (
	"context"
	"errors"
	"fmt"
	"sort"
	"strings"
)

// keyMaterial returns "<type> <base64>" of a public key line, dropping the comment.
func keyMaterial(line string) string {
	f := strings.Fields(line)
	if len(f) < 2 {
		return ""
	}
	return f[0] + " " + f[1]
}

// listSSHKeyNames returns the sorted, de-duplicated names of the workspace keys that carry want.
func (p *Provisioner) listSSHKeyNames(ctx context.Context, want string) ([]string, error) {
	keys, err := retryValue(ctx, p.deps.Retry, func() ([]SSHKey, error) { return p.deps.SSHKeys.List(ctx) })
	if err != nil {
		return nil, fmt.Errorf("listing SSH keys: %w", err)
	}
	set := map[string]struct{}{}
	for i, k := range keys {
		if strings.TrimSpace(k.Name) == "" || keyMaterial(k.PublicKey) == "" {
			return nil, fmt.Errorf("%w: SSH key record %d has no name or key material", ErrInvalidInput, i)
		}
		if keyMaterial(k.PublicKey) == want {
			set[k.Name] = struct{}{}
		}
	}
	names := make([]string, 0, len(set))
	for n := range set {
		names = append(names, n)
	}
	sort.Strings(names)
	return names, nil
}

// EnsureSSHKey step 1. It reuses a workspace key that carries the configured public key (the first
// sorted name when several do) and creates Config.SSHKeyName only when none does. A name clash with
// different key material is reported, never overwritten.
func (p *Provisioner) EnsureSSHKey(ctx context.Context) (string, error) {
	want := keyMaterial(p.cfg.SSHPublicKey)
	if want == "" {
		return "", fmt.Errorf("%w: SSHPublicKey is not a public key line", ErrInvalidInput)
	}
	names, err := p.listSSHKeyNames(ctx, want)
	if err != nil {
		return "", err
	}
	if len(names) == 0 {
		p.log.Info("no matching SSH key, creating one", "name", p.cfg.SSHKeyName)
		_, err = retryValue(ctx, p.deps.Retry, func() (struct{}, error) {
			return struct{}{}, p.deps.SSHKeys.Create(ctx, p.cfg.SSHKeyName, p.cfg.SSHPublicKey)
		})
		switch {
		case errors.Is(err, ErrAlreadyExists):
			// Either a concurrent run created the same key (re-listing finds it) or the name is
			// taken by a different key (re-listing finds nothing).
			p.log.Info("SSH key creation reported that it exists, looking again", "name", p.cfg.SSHKeyName)
		case err != nil:
			return "", fmt.Errorf("creating SSH key %q: %w", p.cfg.SSHKeyName, err)
		}
		if names, err = p.listSSHKeyNames(ctx, want); err != nil {
			return "", err
		}
		if len(names) == 0 {
			return "", fmt.Errorf("%w: SSH key %q exists with different key material", ErrConflict, p.cfg.SSHKeyName)
		}
	} else if len(names) > 1 {
		p.log.Info("several SSH keys carry the key material, using the first sorted name", "count", len(names), "name", names[0])
	}
	return names[0], nil
}

// FindVPC step 2: the one VPC whose name starts with "<ClusterName>-".
func (p *Provisioner) FindVPC(ctx context.Context) (VPC, error) {
	vpcs, err := retryValue(ctx, p.deps.Retry, func() ([]VPC, error) { return p.deps.VPCs.ListVPCs(ctx) })
	if err != nil {
		return VPC{}, fmt.Errorf("listing VPCs: %w", err)
	}
	var match []VPC
	for _, v := range vpcs {
		if strings.HasPrefix(v.Name, p.cfg.ClusterName+"-") {
			match = append(match, v)
		}
	}
	switch len(match) {
	case 0:
		return VPC{}, fmt.Errorf("%w: no VPC named %s-*", ErrNotFound, p.cfg.ClusterName)
	case 1:
		if match[0].ID == "" || match[0].CRN == "" {
			return VPC{}, fmt.Errorf("%w: VPC %q has no id or crn", ErrInvalidInput, match[0].Name)
		}
		return match[0], nil
	}
	return VPC{}, fmt.Errorf("%w: %d VPCs are named %s-*", ErrAmbiguous, len(match), p.cfg.ClusterName)
}

// AttachTransitGateway step 3. The gateway is found by its exact name. A connection to the VPC (same
// network CRN, or the name "<vpc>-vpc") is reused; otherwise one is created.
func (p *Provisioner) AttachTransitGateway(ctx context.Context, vpc VPC) (Connection, error) {
	gws, err := retryValue(ctx, p.deps.Retry, func() ([]Gateway, error) { return p.deps.Transit.ListGateways(ctx) })
	if err != nil {
		return Connection{}, fmt.Errorf("listing transit gateways: %w", err)
	}
	var gw []Gateway
	for _, g := range gws {
		if g.Name == p.cfg.TransitGatewayName {
			gw = append(gw, g)
		}
	}
	if len(gw) == 0 {
		return Connection{}, fmt.Errorf("%w: transit gateway %q", ErrNotFound, p.cfg.TransitGatewayName)
	}
	if len(gw) > 1 {
		return Connection{}, fmt.Errorf("%w: %d transit gateways are named %q", ErrAmbiguous, len(gw), p.cfg.TransitGatewayName)
	}
	connName := vpc.Name + "-vpc"
	find := func() (*Connection, error) {
		conns, err := retryValue(ctx, p.deps.Retry, func() ([]Connection, error) { return p.deps.Transit.ListConnections(ctx, gw[0].ID) })
		if err != nil {
			return nil, fmt.Errorf("listing connections of transit gateway %s: %w", gw[0].ID, err)
		}
		for i := range conns {
			if conns[i].NetworkID == vpc.CRN || conns[i].Name == connName {
				return &conns[i], nil
			}
		}
		return nil, nil
	}
	if c, err := find(); err != nil || c != nil {
		if c != nil {
			p.log.Info("VPC already connected to the transit gateway", "connection", c.ID)
			return *c, nil
		}
		return Connection{}, err
	}
	created, err := retryValue(ctx, p.deps.Retry, func() (Connection, error) {
		return p.deps.Transit.CreateVPCConnection(ctx, gw[0].ID, connName, vpc.CRN)
	})
	if errors.Is(err, ErrAlreadyExists) {
		c, ferr := find()
		if ferr != nil {
			return Connection{}, ferr
		}
		if c == nil {
			return Connection{}, fmt.Errorf("connection %q reported as existing but not listed: %w", connName, err)
		}
		return *c, nil
	}
	if err != nil {
		return Connection{}, fmt.Errorf("connecting VPC %s to transit gateway %s: %w", vpc.Name, gw[0].Name, err)
	}
	return created, nil
}

// hostSubnet picks the subnet that hosts the NLB.
func (p *Provisioner) hostSubnet(subnets []Subnet) (Subnet, error) {
	if p.cfg.NLBSubnetName != "" {
		for _, s := range subnets {
			if s.Name == p.cfg.NLBSubnetName {
				return s, nil
			}
		}
		return Subnet{}, fmt.Errorf("%w: subnet %q", ErrNotFound, p.cfg.NLBSubnetName)
	}
	if len(subnets) != 1 {
		return Subnet{}, fmt.Errorf("%w: the VPC has %d subnets, set NLBSubnetName", ErrInvalidInput, len(subnets))
	}
	return subnets[0], nil
}

// EnsureNLB step 4. It finds or creates the NLB, waits until it is active and returns it with its
// first private IP, in the order the API returns them.
func (p *Provisioner) EnsureNLB(ctx context.Context, vpc VPC) (LoadBalancer, string, error) {
	lbs, err := retryValue(ctx, p.deps.Retry, func() ([]LoadBalancer, error) { return p.deps.LBs.List(ctx) })
	if err != nil {
		return LoadBalancer{}, "", fmt.Errorf("listing load balancers: %w", err)
	}
	var found []LoadBalancer
	for _, lb := range lbs {
		if lb.Name == p.cfg.NLBName {
			found = append(found, lb)
		}
	}
	if len(found) > 1 {
		return LoadBalancer{}, "", fmt.Errorf("%w: %d load balancers are named %q", ErrAmbiguous, len(found), p.cfg.NLBName)
	}
	var lb LoadBalancer
	if len(found) == 1 {
		lb = found[0]
		p.log.Info("NLB already exists", "id", lb.ID)
	} else {
		subnets, err := retryValue(ctx, p.deps.Retry, func() ([]Subnet, error) { return p.deps.VPCs.ListSubnets(ctx, vpc.ID) })
		if err != nil {
			return LoadBalancer{}, "", fmt.Errorf("listing subnets of VPC %s: %w", vpc.ID, err)
		}
		host, err := p.hostSubnet(subnets)
		if err != nil {
			return LoadBalancer{}, "", err
		}
		lb, err = retryValue(ctx, p.deps.Retry, func() (LoadBalancer, error) {
			return p.deps.LBs.Create(ctx, LoadBalancerSpec{Name: p.cfg.NLBName, SubnetIDs: []string{host.ID}, Profile: p.cfg.NLBProfile})
		})
		if err != nil {
			return LoadBalancer{}, "", fmt.Errorf("creating NLB %q: %w", p.cfg.NLBName, err)
		}
	}
	err = p.deps.Poll.Do(ctx, func() error {
		cur, err := p.deps.LBs.Get(ctx, lb.ID)
		if err != nil {
			return err
		}
		switch cur.ProvisioningStatus {
		case LBStatusActive:
			lb = cur
			return nil
		case LBStatusFailed:
			return fmt.Errorf("NLB %s provisioning failed", cur.ID)
		}
		return Transient(fmt.Errorf("NLB %s is %q", cur.ID, cur.ProvisioningStatus))
	})
	if err != nil {
		return LoadBalancer{}, "", fmt.Errorf("waiting for NLB %s: %w", lb.ID, err)
	}
	if len(lb.PrivateIPs) == 0 {
		return LoadBalancer{}, "", fmt.Errorf("%w: NLB %s has no private IPs", ErrNotFound, lb.ID)
	}
	return lb, lb.PrivateIPs[0], nil
}

// EnsureRoutes step 5. In the default routing table of the VPC it makes sure of
//   - 0.0.0.0/0 -> nextHop (deliver) in every zone that has a subnet, and
//   - one delegate_vpc route per subnet CIDR, so VPC-internal traffic does not follow the default route.
//
// A route is identified by (destination, zone). An identical one is kept, a different one is a
// conflict and is NOT replaced.
func (p *Provisioner) EnsureRoutes(ctx context.Context, vpc VPC, nlb LoadBalancer, nextHop string) error {
	if nextHop == "" {
		return fmt.Errorf("%w: next hop for the default route is empty", ErrInvalidInput)
	}
	subnets, err := retryValue(ctx, p.deps.Retry, func() ([]Subnet, error) { return p.deps.VPCs.ListSubnets(ctx, vpc.ID) })
	if err != nil {
		return fmt.Errorf("listing subnets of VPC %s: %w", vpc.ID, err)
	}
	table, err := retryValue(ctx, p.deps.Retry, func() (string, error) { return p.deps.Routes.DefaultRoutingTableID(ctx, vpc.ID) })
	if err != nil {
		return fmt.Errorf("finding the default routing table of VPC %s: %w", vpc.ID, err)
	}
	existing, err := retryValue(ctx, p.deps.Retry, func() ([]Route, error) { return p.deps.Routes.ListRoutes(ctx, vpc.ID, table) })
	if err != nil {
		return fmt.Errorf("listing routes of VPC %s: %w", vpc.ID, err)
	}
	byKey := map[string]Route{}
	for _, r := range existing {
		byKey[r.Destination+"@"+r.Zone] = r
	}

	var want []RouteSpec
	zones := map[string]bool{}
	for _, s := range subnets {
		if s.Zone == "" || s.CIDR == "" {
			return fmt.Errorf("%w: subnet %q has no zone or CIDR", ErrInvalidInput, s.Name)
		}
		if !zones[s.Zone] {
			zones[s.Zone] = true
			want = append(want, RouteSpec{Name: nlb.Name + "-default-" + s.Zone, Destination: "0.0.0.0/0", Zone: s.Zone, Action: RouteActionDeliver, NextHopIP: nextHop})
		}
		want = append(want, RouteSpec{Name: "delegate-" + s.Name, Destination: s.CIDR, Zone: s.Zone, Action: RouteActionDelegateVPC})
	}
	for _, w := range want {
		if cur, ok := byKey[w.Destination+"@"+w.Zone]; ok {
			if cur.Action == w.Action && cur.NextHopIP == w.NextHopIP {
				p.log.Info("route already present", "destination", w.Destination, "zone", w.Zone)
				continue
			}
			// The default route may already point at another private IP of the same NLB.
			if w.Destination == "0.0.0.0/0" && cur.Action == RouteActionDeliver && contains(nlb.PrivateIPs, cur.NextHopIP) {
				p.log.Info("default route already points at the NLB", "zone", w.Zone, "next_hop", cur.NextHopIP)
				continue
			}
			return fmt.Errorf("%w: route %s in %s is %s via %q, wanted %s via %q", ErrConflict, w.Destination, w.Zone, cur.Action, cur.NextHopIP, w.Action, w.NextHopIP)
		}
		w := w
		_, err := retryValue(ctx, p.deps.Retry, func() (struct{}, error) {
			return struct{}{}, p.deps.Routes.CreateRoute(ctx, vpc.ID, table, w)
		})
		if err != nil && !errors.Is(err, ErrAlreadyExists) {
			return fmt.Errorf("creating route %s in %s: %w", w.Destination, w.Zone, err)
		}
		byKey[w.Destination+"@"+w.Zone] = Route{Destination: w.Destination, Zone: w.Zone, Action: w.Action, NextHopIP: w.NextHopIP}
	}
	return nil
}

func contains(list []string, s string) bool {
	for _, v := range list {
		if v == s {
			return true
		}
	}
	return false
}

// EnsureSecurityGroupRule step 6: an inbound rule for all protocols from the PowerVS CIDR in the
// cluster-wide security group "<infra id>-sg-cluster-wide" of the VPC.
func (p *Provisioner) EnsureSecurityGroupRule(ctx context.Context, vpc VPC) (SecurityGroup, error) {
	name := strings.TrimSuffix(vpc.Name, "-vpc") + "-sg-cluster-wide"
	sgs, err := retryValue(ctx, p.deps.Retry, func() ([]SecurityGroup, error) { return p.deps.SGs.List(ctx, vpc.ID) })
	if err != nil {
		return SecurityGroup{}, fmt.Errorf("listing security groups of VPC %s: %w", vpc.ID, err)
	}
	var sg []SecurityGroup
	for _, g := range sgs {
		if g.Name == name {
			sg = append(sg, g)
		}
	}
	if len(sg) == 0 {
		return SecurityGroup{}, fmt.Errorf("%w: security group %q", ErrNotFound, name)
	}
	if len(sg) > 1 {
		return SecurityGroup{}, fmt.Errorf("%w: %d security groups are named %q", ErrAmbiguous, len(sg), name)
	}
	rules, err := retryValue(ctx, p.deps.Retry, func() ([]SGRule, error) { return p.deps.SGs.ListRules(ctx, sg[0].ID) })
	if err != nil {
		return SecurityGroup{}, fmt.Errorf("listing rules of security group %s: %w", sg[0].ID, err)
	}
	for _, r := range rules {
		if r.Direction == "inbound" && r.Protocol == "all" && r.RemoteCIDR == p.cfg.PowerVSCIDR {
			p.log.Info("security group rule already present", "sg", sg[0].ID)
			return sg[0], nil
		}
	}
	spec := SGRuleSpec{Direction: "inbound", Protocol: "all", RemoteCIDR: p.cfg.PowerVSCIDR}
	_, err = retryValue(ctx, p.deps.Retry, func() (struct{}, error) {
		return struct{}{}, p.deps.SGs.CreateRule(ctx, sg[0].ID, spec)
	})
	if err != nil && !errors.Is(err, ErrAlreadyExists) {
		return SecurityGroup{}, fmt.Errorf("creating the rule for %s in security group %s: %w", p.cfg.PowerVSCIDR, sg[0].ID, err)
	}
	return sg[0], nil
}
