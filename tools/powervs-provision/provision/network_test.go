package provision

import (
	"context"
	"errors"
	"strings"
	"testing"
)

var ctx = context.Background()

// ---- retry --------------------------------------------------------------------------------

func TestRetryTransientThenSuccess(t *testing.T) {
	s := &sleeper{}
	n := 0
	err := fastPolicy(s, 5).Do(ctx, func() error {
		n++
		if n < 3 {
			return Transient(errf("503"))
		}
		return nil
	})
	if err != nil || n != 3 {
		t.Fatalf("err=%v attempts=%d", err, n)
	}
	if len(s.waits) != 2 || s.waits[0] != 1e9 || s.waits[1] != 2e9 {
		t.Fatalf("expected exponential backoff 1s,2s, got %v", s.waits)
	}
}

func TestRetryPermanentIsNotRetried(t *testing.T) {
	n := 0
	perm := errf("400 bad request")
	err := fastPolicy(&sleeper{}, 5).Do(ctx, func() error { n++; return perm })
	if !errors.Is(err, perm) || n != 1 {
		t.Fatalf("err=%v attempts=%d", err, n)
	}
}

func TestRetryExhaustedKeepsCause(t *testing.T) {
	cause := errf("429")
	err := fastPolicy(&sleeper{}, 3).Do(ctx, func() error { return Transient(cause) })
	if !errors.Is(err, ErrRetriesExhausted) || !errors.Is(err, cause) {
		t.Fatalf("got %v", err)
	}
}

func TestRetryBackoffIsCapped(t *testing.T) {
	s := &sleeper{}
	_ = fastPolicy(s, 6).Do(ctx, func() error { return Transient(errf("x")) })
	if s.waits[len(s.waits)-1] != 4e9 {
		t.Fatalf("delay not capped at 4s: %v", s.waits)
	}
}

func TestRetryStopsOnCancelledContext(t *testing.T) {
	c, cancel := context.WithCancel(ctx)
	cancel()
	n := 0
	err := fastPolicy(&sleeper{}, 3).Do(c, func() error { n++; return nil })
	if !errors.Is(err, context.Canceled) || n != 0 {
		t.Fatalf("err=%v n=%d", err, n)
	}
}

// ---- config -------------------------------------------------------------------------------

func TestConfigValidation(t *testing.T) {
	h := newHarness()
	for name, mut := range map[string]func(*Config){
		"workspace":   func(c *Config) { c.Workspace = "" },
		"cluster":     func(c *Config) { c.ClusterName = " " },
		"cidr":        func(c *Config) { c.PowerVSCIDR = "nope" },
		"cidr6":       func(c *Config) { c.PowerVSCIDR = "fd00::/64" },
		"workers":     func(c *Config) { c.Workers.Count = 0 },
		"image":       func(c *Config) { c.Workers.ImageID = "" },
		"memory":      func(c *Config) { c.Workers.Memory = 0 },
		"ssh":         func(c *Config) { c.SSHPublicKey = "" },
		"network":     func(c *Config) { c.Workers.NetworkID = "" },
		"systype":     func(c *Config) { c.Workers.SysType = "" },
		"proctype":    func(c *Config) { c.Workers.ProcType = "" },
		"processors":  func(c *Config) { c.Workers.Processors = 0 },
		"everything":  func(c *Config) { *c = Config{} },
		"ignitionnet": func(c *Config) { c.PowerVSCIDR = "" },
	} {
		cfg := baseConfig()
		mut(&cfg)
		if _, err := h.provisioner(cfg); !errors.Is(err, ErrInvalidInput) {
			t.Errorf("%s: expected ErrInvalidInput, got %v", name, err)
		}
	}
	if _, err := h.provisioner(baseConfig()); err != nil {
		t.Fatalf("valid config rejected: %v", err)
	}
}

func TestConfigDefaults(t *testing.T) {
	c := baseConfig().withDefaults()
	if c.TransitGatewayName != "multi-arch-x-px-lon06-1-tg" || c.SSHKeyName != "cicd-key" || c.NLBProfile != "network-fixed" || c.Workers.StorageType != "tier0" {
		t.Fatalf("unexpected defaults: %+v", c)
	}
}

// ---- step 1: SSH key ----------------------------------------------------------------------

func TestSSHKeyZeroMatchesCreatesOnce(t *testing.T) {
	h := newHarness()
	h.ssh.keys = []SSHKey{{Name: "other", PublicKey: testKeyB + " c"}}
	name, err := h.must(t, baseConfig()).EnsureSSHKey(ctx)
	if err != nil || name != "cicd-key" || len(h.ssh.created) != 1 {
		t.Fatalf("name=%q err=%v created=%v", name, err, h.ssh.created)
	}
}

func TestSSHKeyEmptyWorkspaceCreates(t *testing.T) {
	h := newHarness()
	name, err := h.must(t, baseConfig()).EnsureSSHKey(ctx)
	if err != nil || name != "cicd-key" || len(h.ssh.created) != 1 {
		t.Fatalf("name=%q err=%v", name, err)
	}
}

func TestSSHKeyOneMatchReused(t *testing.T) {
	h := newHarness()
	h.ssh.keys = []SSHKey{{Name: "zzz", PublicKey: testKeyB}, {Name: "mine", PublicKey: testKeyA + " other-comment"}}
	name, err := h.must(t, baseConfig()).EnsureSSHKey(ctx)
	if err != nil || name != "mine" || len(h.ssh.created) != 0 {
		t.Fatalf("name=%q err=%v created=%v", name, err, h.ssh.created)
	}
}

func TestSSHKeyMultipleMatchesFirstSortedNoCreate(t *testing.T) {
	h := newHarness()
	h.ssh.keys = []SSHKey{{Name: "zeta", PublicKey: testKeyA}, {Name: "beta", PublicKey: testKeyA + " x"}, {Name: "alpha", PublicKey: testKeyA + " y"}, {Name: "aaa", PublicKey: testKeyB}}
	name, err := h.must(t, baseConfig()).EnsureSSHKey(ctx)
	if err != nil || name != "alpha" || len(h.ssh.created) != 0 {
		t.Fatalf("name=%q err=%v", name, err)
	}
}

func TestSSHKeyRerunDoesNotCreateAgain(t *testing.T) {
	h := newHarness()
	p := h.must(t, baseConfig())
	if _, err := p.EnsureSSHKey(ctx); err != nil {
		t.Fatal(err)
	}
	name, err := p.EnsureSSHKey(ctx)
	if err != nil || name != "cicd-key" || len(h.ssh.created) != 1 {
		t.Fatalf("second run created again: %v", h.ssh.created)
	}
}

func TestSSHKeyCreateFailureIsReported(t *testing.T) {
	h := newHarness()
	h.ssh.createErr = errf("quota exceeded")
	_, err := h.must(t, baseConfig()).EnsureSSHKey(ctx)
	if err == nil || !strings.Contains(err.Error(), "quota exceeded") {
		t.Fatalf("got %v", err)
	}
}

func TestSSHKeyCreatedButNotListedIsConflict(t *testing.T) {
	h := newHarness()
	h.ssh.noop = true
	_, err := h.must(t, baseConfig()).EnsureSSHKey(ctx)
	if !errors.Is(err, ErrConflict) {
		t.Fatalf("got %v", err)
	}
}

func TestSSHKeyAlreadyExistsRaceUsesTheConcurrentKey(t *testing.T) {
	h := newHarness()
	h.ssh.createErr = ErrAlreadyExists
	h.ssh.raceKey = &SSHKey{Name: "cicd-key", PublicKey: testKeyA}
	name, err := h.must(t, baseConfig()).EnsureSSHKey(ctx)
	if err != nil || name != "cicd-key" {
		t.Fatalf("name=%q err=%v", name, err)
	}
}

func TestSSHKeyNameTakenByDifferentKeyIsConflict(t *testing.T) {
	h := newHarness()
	h.ssh.keys = []SSHKey{{Name: "cicd-key", PublicKey: testKeyB}}
	h.ssh.createErr = ErrAlreadyExists
	_, err := h.must(t, baseConfig()).EnsureSSHKey(ctx)
	if !errors.Is(err, ErrConflict) {
		t.Fatalf("got %v", err)
	}
}

func TestSSHKeyMalformedRecordRejected(t *testing.T) {
	h := newHarness()
	h.ssh.keys = []SSHKey{{Name: "", PublicKey: testKeyA}}
	_, err := h.must(t, baseConfig()).EnsureSSHKey(ctx)
	if !errors.Is(err, ErrInvalidInput) || len(h.ssh.created) != 0 {
		t.Fatalf("got %v created=%v", err, h.ssh.created)
	}
}

func TestSSHKeyListRetriedOnTransientError(t *testing.T) {
	h := newHarness()
	h.ssh.keys = []SSHKey{{Name: "mine", PublicKey: testKeyA}}
	h.ssh.listErrs = []error{Transient(errf("503")), Transient(errf("503"))}
	name, err := h.must(t, baseConfig()).EnsureSSHKey(ctx)
	if err != nil || name != "mine" || h.ssh.listCalls != 3 {
		t.Fatalf("name=%q err=%v calls=%d", name, err, h.ssh.listCalls)
	}
}

// ---- step 2: VPC discovery ----------------------------------------------------------------

func TestFindVPC(t *testing.T) {
	h := newHarness()
	v, err := h.must(t, baseConfig()).FindVPC(ctx)
	if err != nil || v.ID != "vpc-1" {
		t.Fatalf("v=%+v err=%v", v, err)
	}
}

func TestFindVPCNone(t *testing.T) {
	h := newHarness()
	h.vpc.vpcs = []VPC{{ID: "x", Name: "unrelated-vpc", CRN: "c"}}
	if _, err := h.must(t, baseConfig()).FindVPC(ctx); !errors.Is(err, ErrNotFound) {
		t.Fatalf("got %v", err)
	}
}

func TestFindVPCAmbiguous(t *testing.T) {
	h := newHarness()
	h.vpc.vpcs = append(h.vpc.vpcs, VPC{ID: "vpc-2", Name: "test-cluster-zzzzz-vpc", CRN: "c2"})
	if _, err := h.must(t, baseConfig()).FindVPC(ctx); !errors.Is(err, ErrAmbiguous) {
		t.Fatalf("got %v", err)
	}
}

func TestFindVPCPrefixMustEndAtDash(t *testing.T) {
	h := newHarness()
	h.vpc.vpcs = []VPC{{ID: "x", Name: "test-cluster2-abc-vpc", CRN: "c"}}
	if _, err := h.must(t, baseConfig()).FindVPC(ctx); !errors.Is(err, ErrNotFound) {
		t.Fatalf("test-cluster2 must not match test-cluster: %v", err)
	}
}

func TestFindVPCListFailure(t *testing.T) {
	h := newHarness()
	h.vpc.err = errf("403 forbidden")
	if _, err := h.must(t, baseConfig()).FindVPC(ctx); err == nil || !strings.Contains(err.Error(), "403") {
		t.Fatalf("got %v", err)
	}
}

// ---- step 3: transit gateway --------------------------------------------------------------

var testVPC = VPC{ID: "vpc-1", Name: "test-cluster-abcde-vpc", CRN: "crn:vpc-1"}

func TestTGNewAttachment(t *testing.T) {
	h := newHarness()
	c, err := h.must(t, baseConfig()).AttachTransitGateway(ctx, testVPC)
	if err != nil || c.ID != "conn-new" || len(h.tg.creates) != 1 || h.tg.creates[0] != "test-cluster-abcde-vpc-vpc" {
		t.Fatalf("c=%+v err=%v creates=%v", c, err, h.tg.creates)
	}
}

func TestTGExistingAttachmentByCRNIsIdempotent(t *testing.T) {
	h := newHarness()
	h.tg.conns = []Connection{{ID: "c-old", Name: "renamed", NetworkID: "crn:vpc-1"}}
	c, err := h.must(t, baseConfig()).AttachTransitGateway(ctx, testVPC)
	if err != nil || c.ID != "c-old" || len(h.tg.creates) != 0 {
		t.Fatalf("c=%+v err=%v creates=%v", c, err, h.tg.creates)
	}
}

func TestTGExistingAttachmentByNameIsIdempotent(t *testing.T) {
	h := newHarness()
	h.tg.conns = []Connection{{ID: "c-old", Name: "test-cluster-abcde-vpc-vpc"}}
	c, err := h.must(t, baseConfig()).AttachTransitGateway(ctx, testVPC)
	if err != nil || c.ID != "c-old" || len(h.tg.creates) != 0 {
		t.Fatalf("c=%+v err=%v", c, err)
	}
}

func TestTGRunTwiceCreatesOnce(t *testing.T) {
	h := newHarness()
	p := h.must(t, baseConfig())
	for i := 0; i < 2; i++ {
		if _, err := p.AttachTransitGateway(ctx, testVPC); err != nil {
			t.Fatal(err)
		}
	}
	if len(h.tg.creates) != 1 {
		t.Fatalf("creates=%v", h.tg.creates)
	}
}

func TestTGCreateRaceAlreadyExists(t *testing.T) {
	h := newHarness()
	h.tg.createErr = ErrAlreadyExists
	h.tg.raceConn = &Connection{ID: "c-race", Name: "test-cluster-abcde-vpc-vpc"}
	c, err := h.must(t, baseConfig()).AttachTransitGateway(ctx, testVPC)
	if err != nil || c.ID != "c-race" {
		t.Fatalf("c=%+v err=%v", c, err)
	}
}

func TestTGAlreadyExistsButNotListedFails(t *testing.T) {
	h := newHarness()
	h.tg.createErr = ErrAlreadyExists
	if _, err := h.must(t, baseConfig()).AttachTransitGateway(ctx, testVPC); err == nil {
		t.Fatal("expected an error")
	}
}

func TestTGGatewayMissingOrAmbiguous(t *testing.T) {
	h := newHarness()
	h.tg.gws = nil
	if _, err := h.must(t, baseConfig()).AttachTransitGateway(ctx, testVPC); !errors.Is(err, ErrNotFound) {
		t.Fatalf("got %v", err)
	}
	h.tg.gws = []Gateway{{ID: "1", Name: "multi-arch-x-px-lon06-1-tg"}, {ID: "2", Name: "multi-arch-x-px-lon06-1-tg"}}
	if _, err := h.must(t, baseConfig()).AttachTransitGateway(ctx, testVPC); !errors.Is(err, ErrAmbiguous) {
		t.Fatalf("got %v", err)
	}
}

func TestTGCreateFailureIsReported(t *testing.T) {
	h := newHarness()
	h.tg.createErr = errf("403 not authorized")
	if _, err := h.must(t, baseConfig()).AttachTransitGateway(ctx, testVPC); err == nil || !strings.Contains(err.Error(), "403") {
		t.Fatalf("got %v", err)
	}
}

func TestTGCreateTransientRetried(t *testing.T) {
	h := newHarness()
	h.tg.createErr = Transient(errf("503"))
	_, err := h.must(t, baseConfig()).AttachTransitGateway(ctx, testVPC)
	if !errors.Is(err, ErrRetriesExhausted) || len(h.tg.creates) != 3 {
		t.Fatalf("err=%v creates=%d", err, len(h.tg.creates))
	}
}

// ---- step 4: NLB --------------------------------------------------------------------------

func TestNLBCreatedAndFirstIPChosen(t *testing.T) {
	h := newHarness()
	lb, ip, err := h.must(t, baseConfig()).EnsureNLB(ctx, testVPC)
	if err != nil || ip != "10.242.0.10" || lb.ID != "lb-1" {
		t.Fatalf("lb=%+v ip=%q err=%v", lb, ip, err)
	}
	if len(h.lb.created) != 1 || h.lb.created[0].Name != "test-cluster-powervs-nlb" || h.lb.created[0].SubnetIDs[0] != "sn-1" || h.lb.created[0].Profile != "network-fixed" {
		t.Fatalf("spec=%+v", h.lb.created)
	}
}

func TestNLBExistingIsReusedNotCreated(t *testing.T) {
	h := newHarness()
	h.lb.lbs = []LoadBalancer{{ID: "lb-old", Name: "test-cluster-powervs-nlb"}}
	h.lb.statuses = []string{"active"}
	h.lb.ips = []string{"10.0.0.7", "10.0.0.8"}
	_, ip, err := h.must(t, baseConfig()).EnsureNLB(ctx, testVPC)
	if err != nil || ip != "10.0.0.7" || len(h.lb.created) != 0 {
		t.Fatalf("ip=%q err=%v created=%v", ip, err, h.lb.created)
	}
}

func TestNLBWaitsForActive(t *testing.T) {
	h := newHarness()
	h.lb.statuses = []string{"create_pending", "create_pending", "update_pending", "active"}
	if _, _, err := h.must(t, baseConfig()).EnsureNLB(ctx, testVPC); err != nil || h.lb.getCalls != 4 {
		t.Fatalf("err=%v gets=%d", err, h.lb.getCalls)
	}
}

func TestNLBNeverActiveTimesOut(t *testing.T) {
	h := newHarness()
	h.lb.statuses = []string{"create_pending"}
	_, _, err := h.must(t, baseConfig()).EnsureNLB(ctx, testVPC)
	if !errors.Is(err, ErrRetriesExhausted) {
		t.Fatalf("got %v", err)
	}
}

func TestNLBFailedStateIsFatalImmediately(t *testing.T) {
	h := newHarness()
	h.lb.statuses = []string{"failed"}
	_, _, err := h.must(t, baseConfig()).EnsureNLB(ctx, testVPC)
	if err == nil || errors.Is(err, ErrRetriesExhausted) || h.lb.getCalls != 1 {
		t.Fatalf("err=%v gets=%d", err, h.lb.getCalls)
	}
}

func TestNLBWithoutIPsFails(t *testing.T) {
	h := newHarness()
	h.lb.ips = nil
	if _, _, err := h.must(t, baseConfig()).EnsureNLB(ctx, testVPC); !errors.Is(err, ErrNotFound) {
		t.Fatalf("got %v", err)
	}
}

func TestNLBSubnetSelection(t *testing.T) {
	h := newHarness()
	h.vpc.subnets = []Subnet{{ID: "a", Name: "sn-a", CIDR: "10.0.0.0/24", Zone: "z1"}, {ID: "b", Name: "sn-b", CIDR: "10.0.1.0/24", Zone: "z2"}}
	if _, _, err := h.must(t, baseConfig()).EnsureNLB(ctx, testVPC); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("several subnets without NLBSubnetName must be rejected, got %v", err)
	}
	cfg := baseConfig()
	cfg.NLBSubnetName = "sn-b"
	if _, _, err := h.must(t, cfg).EnsureNLB(ctx, testVPC); err != nil || h.lb.created[0].SubnetIDs[0] != "b" {
		t.Fatalf("err=%v spec=%+v", err, h.lb.created)
	}
	cfg.NLBSubnetName = "missing"
	h2 := newHarness()
	h2.vpc.subnets = h.vpc.subnets
	if _, _, err := h2.must(t, cfg).EnsureNLB(ctx, testVPC); !errors.Is(err, ErrNotFound) {
		t.Fatalf("got %v", err)
	}
}

func TestNLBDuplicateNamesAmbiguous(t *testing.T) {
	h := newHarness()
	h.lb.lbs = []LoadBalancer{{ID: "1", Name: "test-cluster-powervs-nlb"}, {ID: "2", Name: "test-cluster-powervs-nlb"}}
	if _, _, err := h.must(t, baseConfig()).EnsureNLB(ctx, testVPC); !errors.Is(err, ErrAmbiguous) {
		t.Fatalf("got %v", err)
	}
}

func TestNLBCreateFailure(t *testing.T) {
	h := newHarness()
	h.lb.createErr = errf("400 invalid profile")
	if _, _, err := h.must(t, baseConfig()).EnsureNLB(ctx, testVPC); err == nil || !strings.Contains(err.Error(), "invalid profile") {
		t.Fatalf("got %v", err)
	}
}

func TestNLBPollRetriesTransientGet(t *testing.T) {
	h := newHarness()
	h.lb.getFailOne = Transient(errf("502"))
	h.lb.statuses = []string{"active"}
	if _, _, err := h.must(t, baseConfig()).EnsureNLB(ctx, testVPC); err != nil {
		t.Fatal(err)
	}
}

// ---- step 5: routes -----------------------------------------------------------------------

var testNLB = LoadBalancer{ID: "lb-1", Name: "nlb", PrivateIPs: []string{"10.242.0.10", "10.242.0.11"}}

func TestRoutesDefaultAndPerSubnet(t *testing.T) {
	h := newHarness()
	h.vpc.subnets = []Subnet{
		{ID: "a", Name: "sn-a", CIDR: "10.242.0.0/24", Zone: "eu-gb-1"},
		{ID: "b", Name: "sn-b", CIDR: "10.242.1.0/24", Zone: "eu-gb-2"},
		{ID: "c", Name: "sn-c", CIDR: "10.242.2.0/24", Zone: "eu-gb-2"},
	}
	if err := h.must(t, baseConfig()).EnsureRoutes(ctx, testVPC, testNLB, "10.242.0.10"); err != nil {
		t.Fatal(err)
	}
	var defaults, delegates int
	for _, r := range h.routes.created {
		switch r.Destination {
		case "0.0.0.0/0":
			defaults++
			if r.Action != RouteActionDeliver || r.NextHopIP != "10.242.0.10" {
				t.Errorf("bad default route %+v", r)
			}
		default:
			delegates++
			if r.Action != RouteActionDelegateVPC || r.NextHopIP != "" {
				t.Errorf("bad delegate route %+v", r)
			}
		}
	}
	if defaults != 2 || delegates != 3 {
		t.Fatalf("defaults=%d (one per zone) delegates=%d (one per subnet): %+v", defaults, delegates, h.routes.created)
	}
	for _, r := range h.routes.created {
		if r.Name == "" {
			t.Errorf("route without a name: %+v", r)
		}
	}
}

func TestRoutesRerunCreatesNoDuplicates(t *testing.T) {
	h := newHarness()
	p := h.must(t, baseConfig())
	for i := 0; i < 3; i++ {
		if err := p.EnsureRoutes(ctx, testVPC, testNLB, "10.242.0.10"); err != nil {
			t.Fatal(err)
		}
	}
	if len(h.routes.created) != 2 {
		t.Fatalf("expected 2 routes (default + delegate), got %+v", h.routes.created)
	}
}

func TestRoutesDefaultPointingAtOtherNLBIPIsAccepted(t *testing.T) {
	h := newHarness()
	h.routes.routes = []Route{{Destination: "0.0.0.0/0", Zone: "eu-gb-1", Action: RouteActionDeliver, NextHopIP: "10.242.0.11"}}
	if err := h.must(t, baseConfig()).EnsureRoutes(ctx, testVPC, testNLB, "10.242.0.10"); err != nil {
		t.Fatal(err)
	}
	for _, r := range h.routes.created {
		if r.Destination == "0.0.0.0/0" {
			t.Fatalf("default route must not be re-created: %+v", r)
		}
	}
}

func TestRoutesConflictingDefaultIsNotOverwritten(t *testing.T) {
	h := newHarness()
	h.routes.routes = []Route{{Destination: "0.0.0.0/0", Zone: "eu-gb-1", Action: RouteActionDeliver, NextHopIP: "192.0.2.1"}}
	err := h.must(t, baseConfig()).EnsureRoutes(ctx, testVPC, testNLB, "10.242.0.10")
	if !errors.Is(err, ErrConflict) || len(h.routes.created) != 0 {
		t.Fatalf("err=%v created=%v", err, h.routes.created)
	}
}

func TestRoutesExistingDelegateWithWrongActionConflicts(t *testing.T) {
	h := newHarness()
	h.routes.routes = []Route{{Destination: "10.242.0.0/24", Zone: "eu-gb-1", Action: RouteActionDeliver, NextHopIP: "1.1.1.1"}}
	if err := h.must(t, baseConfig()).EnsureRoutes(ctx, testVPC, testNLB, "10.242.0.10"); !errors.Is(err, ErrConflict) {
		t.Fatalf("got %v", err)
	}
}

func TestRoutesAlreadyExistsOnCreateIsTolerated(t *testing.T) {
	h := newHarness()
	h.routes.createErr = map[string]error{"10.242.0.0/24": ErrAlreadyExists}
	if err := h.must(t, baseConfig()).EnsureRoutes(ctx, testVPC, testNLB, "10.242.0.10"); err != nil {
		t.Fatal(err)
	}
}

func TestRoutesCreateFailureReported(t *testing.T) {
	h := newHarness()
	h.routes.createErr = map[string]error{"0.0.0.0/0": errf("422 unprocessable")}
	err := h.must(t, baseConfig()).EnsureRoutes(ctx, testVPC, testNLB, "10.242.0.10")
	if err == nil || !strings.Contains(err.Error(), "422") {
		t.Fatalf("got %v", err)
	}
}

func TestRoutesEmptyNextHopRejected(t *testing.T) {
	h := newHarness()
	if err := h.must(t, baseConfig()).EnsureRoutes(ctx, testVPC, testNLB, ""); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("got %v", err)
	}
}

func TestRoutesSubnetWithoutZoneRejected(t *testing.T) {
	h := newHarness()
	h.vpc.subnets = []Subnet{{ID: "a", Name: "sn", CIDR: "10.0.0.0/24"}}
	if err := h.must(t, baseConfig()).EnsureRoutes(ctx, testVPC, testNLB, "10.0.0.5"); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("got %v", err)
	}
}

// ---- step 6: security group ---------------------------------------------------------------

func TestSGRuleCreated(t *testing.T) {
	h := newHarness()
	sg, err := h.must(t, baseConfig()).EnsureSecurityGroupRule(ctx, testVPC)
	if err != nil || sg.ID != "sg-1" || len(h.sg.created) != 1 {
		t.Fatalf("sg=%+v err=%v", sg, err)
	}
	r := h.sg.created[0]
	if r.Direction != "inbound" || r.Protocol != "all" || r.RemoteCIDR != "192.168.200.0/24" {
		t.Fatalf("rule=%+v", r)
	}
}

func TestSGRuleAlreadyPresentNotDuplicated(t *testing.T) {
	h := newHarness()
	h.sg.rules = []SGRule{{Direction: "inbound", Protocol: "all", RemoteCIDR: "192.168.200.0/24"}}
	if _, err := h.must(t, baseConfig()).EnsureSecurityGroupRule(ctx, testVPC); err != nil || len(h.sg.created) != 0 {
		t.Fatalf("err=%v created=%v", err, h.sg.created)
	}
}

func TestSGRuleForOtherCIDRDoesNotCount(t *testing.T) {
	h := newHarness()
	h.sg.rules = []SGRule{{Direction: "inbound", Protocol: "all", RemoteCIDR: "10.0.0.0/8"}, {Direction: "outbound", Protocol: "all", RemoteCIDR: "192.168.200.0/24"}}
	if _, err := h.must(t, baseConfig()).EnsureSecurityGroupRule(ctx, testVPC); err != nil || len(h.sg.created) != 1 {
		t.Fatalf("err=%v created=%v", err, h.sg.created)
	}
}

func TestSGMissingAmbiguousAndFailures(t *testing.T) {
	h := newHarness()
	h.sg.sgs = nil
	if _, err := h.must(t, baseConfig()).EnsureSecurityGroupRule(ctx, testVPC); !errors.Is(err, ErrNotFound) {
		t.Fatalf("got %v", err)
	}
	h.sg.sgs = []SecurityGroup{{ID: "1", Name: "test-cluster-abcde-sg-cluster-wide"}, {ID: "2", Name: "test-cluster-abcde-sg-cluster-wide"}}
	if _, err := h.must(t, baseConfig()).EnsureSecurityGroupRule(ctx, testVPC); !errors.Is(err, ErrAmbiguous) {
		t.Fatalf("got %v", err)
	}
	h2 := newHarness()
	h2.sg.createErr = errf("403")
	if _, err := h2.must(t, baseConfig()).EnsureSecurityGroupRule(ctx, testVPC); err == nil {
		t.Fatal("expected failure")
	}
	h3 := newHarness()
	h3.sg.createErr = ErrAlreadyExists
	if _, err := h3.must(t, baseConfig()).EnsureSecurityGroupRule(ctx, testVPC); err != nil {
		t.Fatalf("an existing rule is fine: %v", err)
	}
}
