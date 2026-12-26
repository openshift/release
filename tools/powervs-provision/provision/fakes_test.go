package provision

import (
	"context"
	"fmt"
	"strings"
	"time"
)

// In-memory fakes for every port. They record calls and can be told to fail.

type fakeSSH struct {
	keys      []SSHKey
	createErr error
	noop      bool // Create succeeds without adding the key
	raceKey   *SSHKey
	listErrs  []error
	created   []string
	listCalls int
}

func (f *fakeSSH) List(context.Context) ([]SSHKey, error) {
	f.listCalls++
	if len(f.listErrs) > 0 {
		e := f.listErrs[0]
		f.listErrs = f.listErrs[1:]
		if e != nil {
			return nil, e
		}
	}
	return append([]SSHKey(nil), f.keys...), nil
}

func (f *fakeSSH) Create(_ context.Context, name, key string) error {
	if f.raceKey != nil {
		// a concurrent run created its key between our listing and our create call
		f.keys = append(f.keys, *f.raceKey)
	}
	if f.createErr != nil {
		return f.createErr
	}
	f.created = append(f.created, name)
	if !f.noop {
		f.keys = append(f.keys, SSHKey{Name: name, PublicKey: key})
	}
	return nil
}

type fakeVPC struct {
	vpcs    []VPC
	subnets []Subnet
	err     error
}

func (f *fakeVPC) ListVPCs(context.Context) ([]VPC, error) { return f.vpcs, f.err }
func (f *fakeVPC) ListSubnets(context.Context, string) ([]Subnet, error) {
	return f.subnets, f.err
}

type fakeTG struct {
	gws       []Gateway
	conns     []Connection
	createErr error
	// raceConn is added to conns when Create is called, to simulate a concurrent creator
	raceConn *Connection
	creates  []string
}

func (f *fakeTG) ListGateways(context.Context) ([]Gateway, error) { return f.gws, nil }
func (f *fakeTG) ListConnections(context.Context, string) ([]Connection, error) {
	return append([]Connection(nil), f.conns...), nil
}
func (f *fakeTG) CreateVPCConnection(_ context.Context, _, name, crn string) (Connection, error) {
	f.creates = append(f.creates, name)
	if f.raceConn != nil {
		f.conns = append(f.conns, *f.raceConn)
	}
	if f.createErr != nil {
		return Connection{}, f.createErr
	}
	c := Connection{ID: "conn-new", Name: name, NetworkID: crn}
	f.conns = append(f.conns, c)
	return c, nil
}

type fakeLB struct {
	lbs        []LoadBalancer
	createErr  error
	statuses   []string // statuses returned by successive Get calls; the last one repeats
	ips        []string
	created    []LoadBalancerSpec
	getCalls   int
	getFailOne error
}

func (f *fakeLB) List(context.Context) ([]LoadBalancer, error) { return f.lbs, nil }
func (f *fakeLB) Create(_ context.Context, spec LoadBalancerSpec) (LoadBalancer, error) {
	if f.createErr != nil {
		return LoadBalancer{}, f.createErr
	}
	f.created = append(f.created, spec)
	lb := LoadBalancer{ID: "lb-1", Name: spec.Name, ProvisioningStatus: "create_pending"}
	f.lbs = append(f.lbs, lb)
	return lb, nil
}
func (f *fakeLB) Get(_ context.Context, id string) (LoadBalancer, error) {
	f.getCalls++
	if f.getFailOne != nil {
		e := f.getFailOne
		f.getFailOne = nil
		return LoadBalancer{}, e
	}
	if len(f.statuses) == 0 {
		for _, lb := range f.lbs {
			if lb.ID == id {
				return lb, nil
			}
		}
		return LoadBalancer{}, ErrNotFound
	}
	st := f.statuses[0]
	if len(f.statuses) > 1 {
		f.statuses = f.statuses[1:]
	}
	return LoadBalancer{ID: id, Name: "lb", ProvisioningStatus: st, PrivateIPs: f.ips}, nil
}

type fakeRoutes struct {
	table     string
	routes    []Route
	createErr map[string]error // by destination
	created   []RouteSpec
}

func (f *fakeRoutes) DefaultRoutingTableID(context.Context, string) (string, error) {
	return f.table, nil
}
func (f *fakeRoutes) ListRoutes(context.Context, string, string) ([]Route, error) {
	return append([]Route(nil), f.routes...), nil
}
func (f *fakeRoutes) CreateRoute(_ context.Context, _, _ string, s RouteSpec) error {
	if e := f.createErr[s.Destination]; e != nil {
		return e
	}
	f.created = append(f.created, s)
	f.routes = append(f.routes, Route{Destination: s.Destination, Zone: s.Zone, Action: s.Action, NextHopIP: s.NextHopIP})
	return nil
}

type fakeSG struct {
	sgs       []SecurityGroup
	rules     []SGRule
	createErr error
	created   []SGRuleSpec
}

func (f *fakeSG) List(context.Context, string) ([]SecurityGroup, error) { return f.sgs, nil }
func (f *fakeSG) ListRules(context.Context, string) ([]SGRule, error)   { return f.rules, nil }
func (f *fakeSG) CreateRule(_ context.Context, _ string, s SGRuleSpec) error {
	if f.createErr != nil {
		return f.createErr
	}
	f.created = append(f.created, s)
	f.rules = append(f.rules, SGRule{Direction: s.Direction, Protocol: s.Protocol, RemoteCIDR: s.RemoteCIDR})
	return nil
}

type fakePVM struct {
	instances []PVMInstance
	createErr []error // consumed one per Create call
	created   []PVMInstanceSpec
	// statuses: per instance ID, the statuses returned by successive Get calls (last repeats)
	statuses map[string][]string
	started  []string
	startErr error
}

func (f *fakePVM) List(context.Context) ([]PVMInstance, error) {
	return append([]PVMInstance(nil), f.instances...), nil
}
func (f *fakePVM) Create(_ context.Context, s PVMInstanceSpec) (PVMInstance, error) {
	if len(f.createErr) > 0 {
		e := f.createErr[0]
		f.createErr = f.createErr[1:]
		if e != nil {
			return PVMInstance{}, e
		}
	}
	f.created = append(f.created, s)
	in := PVMInstance{ID: "id-" + s.Name, Name: s.Name, Status: PVMStatusBuild}
	f.instances = append(f.instances, in)
	return in, nil
}
func (f *fakePVM) Get(_ context.Context, id string) (PVMInstance, error) {
	name := strings.TrimPrefix(id, "id-")
	if st := f.statuses[id]; len(st) > 0 {
		s := st[0]
		if len(st) > 1 {
			f.statuses[id] = st[1:]
		}
		return PVMInstance{ID: id, Name: name, Status: s}, nil
	}
	return PVMInstance{ID: id, Name: name, Status: PVMStatusActive}, nil
}
func (f *fakePVM) Start(_ context.Context, id string) error {
	if f.startErr != nil {
		return f.startErr
	}
	f.started = append(f.started, id)
	f.statuses[id] = []string{PVMStatusActive}
	return nil
}

// fakeRunner answers oc calls from a script keyed by the first three arguments.
type fakeRunner struct {
	calls   [][]string
	handler func(call int, args []string) (CommandResult, error)
}

func (f *fakeRunner) Run(_ context.Context, name string, args ...string) (CommandResult, error) {
	f.calls = append(f.calls, append([]string{name}, args...))
	return f.handler(len(f.calls), args)
}

func (f *fakeRunner) approveCalls() [][]string {
	var out [][]string
	for _, c := range f.calls {
		if len(c) > 3 && c[1] == "adm" && c[2] == "certificate" && c[3] == "approve" {
			out = append(out, c)
		}
	}
	return out
}

// noSleep makes retries instant and counts the waits.
type sleeper struct{ waits []time.Duration }

func (s *sleeper) sleep(_ context.Context, d time.Duration) error {
	s.waits = append(s.waits, d)
	return nil
}

func fastPolicy(s *sleeper, attempts int) RetryPolicy {
	return RetryPolicy{MaxAttempts: attempts, InitialDelay: time.Second, MaxDelay: 4 * time.Second, Sleep: s.sleep}
}

const (
	testKeyA = "ssh-rsa AAAAtestkeyA"
	testKeyB = "ssh-rsa AAAAotherkeyB"
)

func baseConfig() Config {
	return Config{
		Workspace:    "multi-arch-x-px-lon06-1",
		ClusterName:  "test-cluster",
		PowerVSCIDR:  "192.168.200.0/24",
		SSHPublicKey: testKeyA + " profile-comment",
		Workers: WorkerSpec{
			Count: 2, ImageID: "img-1", NetworkID: "net-1", SysType: "s922", ProcType: "shared",
			Memory: 16, Processors: 0.5,
		},
	}
}

type harness struct {
	ssh    *fakeSSH
	vpc    *fakeVPC
	tg     *fakeTG
	lb     *fakeLB
	routes *fakeRoutes
	sg     *fakeSG
	pvm    *fakePVM
	run    *fakeRunner
	sl     *sleeper
}

func newHarness() *harness {
	h := &harness{
		ssh: &fakeSSH{},
		vpc: &fakeVPC{
			vpcs: []VPC{{ID: "vpc-1", Name: "test-cluster-abcde-vpc", CRN: "crn:vpc-1"}, {ID: "vpc-x", Name: "other-vpc", CRN: "crn:x"}},
			subnets: []Subnet{
				{ID: "sn-1", Name: "sn-a", CIDR: "10.242.0.0/24", Zone: "eu-gb-1"},
			},
		},
		tg:     &fakeTG{gws: []Gateway{{ID: "gw-1", Name: "multi-arch-x-px-lon06-1-tg"}}},
		lb:     &fakeLB{statuses: []string{"create_pending", "active"}, ips: []string{"10.242.0.10", "10.242.0.11"}},
		routes: &fakeRoutes{table: "rt-1"},
		sg:     &fakeSG{sgs: []SecurityGroup{{ID: "sg-1", Name: "test-cluster-abcde-sg-cluster-wide"}}},
		pvm:    &fakePVM{statuses: map[string][]string{}},
		sl:     &sleeper{},
	}
	return h
}

func (h *harness) provisioner(cfg Config) (*Provisioner, error) {
	return New(cfg, Deps{
		SSHKeys: h.ssh, VPCs: h.vpc, Transit: h.tg, LBs: h.lb, Routes: h.routes, SGs: h.sg,
		Instances: h.pvm, Runner: h.run,
		Retry: fastPolicy(h.sl, 3), Poll: fastPolicy(h.sl, 5), CSRPoll: fastPolicy(h.sl, 4),
	})
}

func (h *harness) must(t interface {
	Helper()
	Fatalf(string, ...any)
}, cfg Config) *Provisioner {
	t.Helper()
	p, err := h.provisioner(cfg)
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	return p
}

func errf(format string, a ...any) error { return fmt.Errorf(format, a...) }
