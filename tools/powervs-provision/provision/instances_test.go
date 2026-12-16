package provision

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"os"
	"strings"
	"testing"
)

// ---- Ignition / cloud-init ----------------------------------------------------------------

func TestIgnitionIPIsThirdHost(t *testing.T) {
	for cidr, want := range map[string]string{
		"192.168.200.0/24":  "192.168.200.3",
		"10.20.30.64/26":    "10.20.30.67",
		"192.168.200.77/24": "192.168.200.3", // host bits are masked, like cidrhost()
	} {
		got, err := IgnitionIP(cidr)
		if err != nil || got != want {
			t.Errorf("%s: got %q err=%v want %q", cidr, got, err, want)
		}
	}
	for _, bad := range []string{"", "x", "fd00::/64", "10.0.0.0/31", "10.0.0.0/32"} {
		if _, err := IgnitionIP(bad); !errors.Is(err, ErrInvalidInput) {
			t.Errorf("%q: expected ErrInvalidInput, got %v", bad, err)
		}
	}
}

func TestIgnitionDocument(t *testing.T) {
	raw, err := RenderIgnition("192.168.200.3", "test-cluster-worker-1")
	if err != nil {
		t.Fatal(err)
	}
	var doc struct {
		Ignition struct {
			Version string `json:"version"`
			Config  struct {
				Merge []struct {
					Source string `json:"source"`
				} `json:"merge"`
			} `json:"config"`
		} `json:"ignition"`
		Systemd struct {
			Units []struct {
				Name    string `json:"name"`
				Enabled bool   `json:"enabled"`
			} `json:"units"`
		} `json:"systemd"`
		Storage struct {
			Files []struct {
				Path     string `json:"path"`
				Mode     int    `json:"mode"`
				Contents struct {
					Source string `json:"source"`
				} `json:"contents"`
			} `json:"files"`
		} `json:"storage"`
	}
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatalf("not valid JSON: %v", err)
	}
	if doc.Ignition.Version != "3.4.0" {
		t.Errorf("version %q", doc.Ignition.Version)
	}
	if len(doc.Ignition.Config.Merge) != 1 || doc.Ignition.Config.Merge[0].Source != "http://192.168.200.3:8080/ignition/worker.ign" {
		t.Errorf("merge source: %+v", doc.Ignition.Config.Merge)
	}
	if len(doc.Systemd.Units) != 1 || doc.Systemd.Units[0].Name != "afterburn-hostname.service" || !doc.Systemd.Units[0].Enabled {
		t.Errorf("units: %+v", doc.Systemd.Units)
	}
	files := map[string]string{}
	modes := map[string]int{}
	for _, f := range doc.Storage.Files {
		const prefix = "data:text/plain;base64,"
		if !strings.HasPrefix(f.Contents.Source, prefix) {
			t.Fatalf("file %s source %q", f.Path, f.Contents.Source)
		}
		b, err := base64.StdEncoding.DecodeString(strings.TrimPrefix(f.Contents.Source, prefix))
		if err != nil {
			t.Fatal(err)
		}
		files[f.Path] = string(b)
		modes[f.Path] = f.Mode
	}
	if files["/etc/hostname"] != "test-cluster-worker-1" || modes["/etc/hostname"] != 420 {
		t.Errorf("hostname file: %q mode %d", files["/etc/hostname"], modes["/etc/hostname"])
	}
	d := files["/etc/NetworkManager/dispatcher.d/20-ethtool"]
	if !strings.Contains(d, "ethtool --offload env2 tx-checksumming off") || !strings.Contains(d, "NetworkManager-wait-online") || modes["/etc/NetworkManager/dispatcher.d/20-ethtool"] != 493 {
		t.Errorf("dispatcher: %q", d)
	}
}

func TestUserDataIsBase64OfTheIgnition(t *testing.T) {
	ud, err := RenderUserData("10.0.0.3", "w-0")
	if err != nil {
		t.Fatal(err)
	}
	raw, err := base64.StdEncoding.DecodeString(ud)
	if err != nil || !json.Valid(raw) || !strings.Contains(string(raw), "http://10.0.0.3:8080/ignition/worker.ign") {
		t.Fatalf("err=%v raw=%s", err, raw)
	}
}

func TestIgnitionRejectsBadInput(t *testing.T) {
	if _, err := RenderIgnition("not-an-ip", "w"); !errors.Is(err, ErrInvalidInput) {
		t.Errorf("got %v", err)
	}
	if _, err := RenderIgnition("10.0.0.3", ""); !errors.Is(err, ErrInvalidInput) {
		t.Errorf("got %v", err)
	}
}

func TestIgnitionHostnameIsEscapedNotInjected(t *testing.T) {
	raw, err := RenderIgnition("10.0.0.3", `w"},{"x":"`)
	if err != nil || !json.Valid(raw) {
		t.Fatalf("err=%v valid=%v", err, json.Valid(raw))
	}
}

// ---- step 7: instances --------------------------------------------------------------------

func TestInstancesCreated(t *testing.T) {
	h := newHarness()
	got, err := h.must(t, baseConfig()).EnsureInstances(ctx, "cicd-key")
	if err != nil || len(got) != 2 || len(h.pvm.created) != 2 {
		t.Fatalf("got=%v err=%v", got, err)
	}
	s := h.pvm.created[1]
	if s.Name != "test-cluster-worker-1" || s.KeyName != "cicd-key" || s.ImageID != "img-1" || s.NetworkID != "net-1" ||
		s.SysType != "s922" || s.ProcType != "shared" || s.Memory != 16 || s.Processors != 0.5 || s.StorageType != "tier0" {
		t.Fatalf("spec=%+v", s)
	}
	raw, err := base64.StdEncoding.DecodeString(s.UserData)
	hostnameB64 := base64.StdEncoding.EncodeToString([]byte("test-cluster-worker-1"))
	if err != nil || !strings.Contains(string(raw), "http://192.168.200.3:8080/ignition/worker.ign") || !strings.Contains(string(raw), hostnameB64) {
		t.Fatalf("user data does not carry the Ignition config for this worker: %v %s", err, raw)
	}
}

func TestInstancesRerunDoesNotRecreate(t *testing.T) {
	h := newHarness()
	p := h.must(t, baseConfig())
	if _, err := p.EnsureInstances(ctx, "k"); err != nil {
		t.Fatal(err)
	}
	got, err := p.EnsureInstances(ctx, "k")
	if err != nil || len(got) != 2 || len(h.pvm.created) != 2 {
		t.Fatalf("created=%d err=%v", len(h.pvm.created), err)
	}
}

func TestInstancesOnlyMissingOnesCreated(t *testing.T) {
	h := newHarness()
	h.pvm.instances = []PVMInstance{{ID: "id-test-cluster-worker-0", Name: "test-cluster-worker-0", Status: PVMStatusActive}, {ID: "b", Name: "bastion-0"}}
	got, err := h.must(t, baseConfig()).EnsureInstances(ctx, "k")
	if err != nil || len(h.pvm.created) != 1 || h.pvm.created[0].Name != "test-cluster-worker-1" || got[0].Name != "test-cluster-worker-0" || got[1].Name != "test-cluster-worker-1" {
		t.Fatalf("got=%v created=%v err=%v", got, h.pvm.created, err)
	}
}

func TestInstancesCreateRetriedOnTransient(t *testing.T) {
	h := newHarness()
	h.pvm.createErr = []error{Transient(errf("503")), nil}
	got, err := h.must(t, baseConfig()).EnsureInstances(ctx, "k")
	if err != nil || len(got) != 2 {
		t.Fatalf("got=%v err=%v", got, err)
	}
}

func TestInstancesCreatePermanentFailureStopsAndNamesInstance(t *testing.T) {
	h := newHarness()
	h.pvm.createErr = []error{errf("400 image not found")}
	_, err := h.must(t, baseConfig()).EnsureInstances(ctx, "k")
	if err == nil || !strings.Contains(err.Error(), "test-cluster-worker-0") || !strings.Contains(err.Error(), "image not found") || len(h.pvm.created) != 0 {
		t.Fatalf("err=%v", err)
	}
}

func TestInstancesRequireKeyName(t *testing.T) {
	h := newHarness()
	if _, err := h.must(t, baseConfig()).EnsureInstances(ctx, ""); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("got %v", err)
	}
}

// ---- step 8: start ------------------------------------------------------------------------

func twoInstances() []PVMInstance {
	return []PVMInstance{{ID: "id-w0", Name: "w0"}, {ID: "id-w1", Name: "w1"}}
}

func TestStartShutoffInstanceIsStartedAndWaitedFor(t *testing.T) {
	h := newHarness()
	h.pvm.statuses["id-w0"] = []string{PVMStatusShutoff}
	got, err := h.must(t, baseConfig()).StartInstances(ctx, twoInstances())
	if err != nil || len(h.pvm.started) != 1 || h.pvm.started[0] != "id-w0" {
		t.Fatalf("started=%v err=%v", h.pvm.started, err)
	}
	for _, in := range got {
		if in.Status != PVMStatusActive {
			t.Fatalf("not active: %+v", in)
		}
	}
}

func TestStartActiveInstanceIsNotStartedAgain(t *testing.T) {
	h := newHarness()
	if _, err := h.must(t, baseConfig()).StartInstances(ctx, twoInstances()); err != nil || len(h.pvm.started) != 0 {
		t.Fatalf("started=%v err=%v", h.pvm.started, err)
	}
}

func TestStartWaitsForBuild(t *testing.T) {
	h := newHarness()
	h.pvm.statuses["id-w0"] = []string{PVMStatusBuild, PVMStatusBuild, PVMStatusActive}
	if _, err := h.must(t, baseConfig()).StartInstances(ctx, twoInstances()); err != nil || len(h.pvm.started) != 0 {
		t.Fatalf("started=%v err=%v", h.pvm.started, err)
	}
	if len(h.sl.waits) != 2 {
		t.Fatalf("expected two waits, got %v", h.sl.waits)
	}
}

func TestStartErrorStateIsFatalAtOnce(t *testing.T) {
	h := newHarness()
	h.pvm.statuses["id-w0"] = []string{PVMStatusError}
	_, err := h.must(t, baseConfig()).StartInstances(ctx, twoInstances())
	if err == nil || errors.Is(err, ErrRetriesExhausted) || !strings.Contains(err.Error(), "ERROR") || len(h.sl.waits) != 0 {
		t.Fatalf("err=%v waits=%v", err, h.sl.waits)
	}
}

func TestStartAPIFailureIsReported(t *testing.T) {
	h := newHarness()
	h.pvm.statuses["id-w0"] = []string{PVMStatusShutoff}
	h.pvm.startErr = errf("409 resource locked")
	_, err := h.must(t, baseConfig()).StartInstances(ctx, twoInstances())
	if err == nil || !strings.Contains(err.Error(), "resource locked") {
		t.Fatalf("got %v", err)
	}
}

func TestStartNeverActiveTimesOut(t *testing.T) {
	h := newHarness()
	h.pvm.statuses["id-w0"] = []string{PVMStatusBuild}
	_, err := h.must(t, baseConfig()).StartInstances(ctx, twoInstances())
	if !errors.Is(err, ErrRetriesExhausted) {
		t.Fatalf("got %v", err)
	}
}

// ---- step 9: certificate approval ---------------------------------------------------------

const nodesNone = `{"items":[{"metadata":{"name":"master-0"},"status":{"conditions":[{"type":"Ready","status":"True"}]}}]}`
const nodesAll = `{"items":[
 {"metadata":{"name":"master-0"},"status":{"conditions":[{"type":"Ready","status":"True"}]}},
 {"metadata":{"name":"w0.example.com"},"status":{"conditions":[{"type":"Ready","status":"True"}]}},
 {"metadata":{"name":"w1.example.com"},"status":{"conditions":[{"type":"Ready","status":"True"}]}}]}`
const nodesOneNotReady = `{"items":[
 {"metadata":{"name":"w0.example.com"},"status":{"conditions":[{"type":"Ready","status":"True"}]}},
 {"metadata":{"name":"w1.example.com"},"status":{"conditions":[{"type":"Ready","status":"False"}]}}]}`
const csrsPending = `{"items":[
 {"metadata":{"name":"csr-a"},"status":{}},
 {"metadata":{"name":"csr-b"},"status":{"conditions":[{"type":"Approved"}]}},
 {"metadata":{"name":"csr-c"}}]}`
const csrsNone = `{"items":[{"metadata":{"name":"csr-b"},"status":{"conditions":[{"type":"Approved"}]}}]}`

func ok(out string) (CommandResult, error) { return CommandResult{Stdout: out}, nil }
func fail(code int, msg string) (CommandResult, error) {
	return CommandResult{ExitCode: code, Stderr: msg}, nil
}

func csrHarness(handler func(call int, args []string) (CommandResult, error)) (*harness, *Provisioner) {
	h := newHarness()
	h.run = &fakeRunner{handler: handler}
	p, err := h.provisioner(baseConfig())
	if err != nil {
		panic(err)
	}
	return h, p
}

func workers() []PVMInstance { return []PVMInstance{{Name: "w0"}, {Name: "w1"}} }

func TestCSRAlreadyReadyApprovesNothing(t *testing.T) {
	h, p := csrHarness(func(_ int, a []string) (CommandResult, error) { return ok(nodesAll) })
	if err := p.ApproveCertificates(ctx, workers()); err != nil || len(h.run.approveCalls()) != 0 {
		t.Fatalf("err=%v approves=%v", err, h.run.approveCalls())
	}
}

func TestCSRApprovesOnlyPendingThenSucceeds(t *testing.T) {
	nodeCalls := 0
	h, p := csrHarness(func(_ int, a []string) (CommandResult, error) {
		switch {
		case a[0] == "get" && a[1] == "nodes":
			nodeCalls++
			if nodeCalls == 1 {
				return ok(nodesNone)
			}
			return ok(nodesAll)
		case a[0] == "get" && a[1] == "csr":
			return ok(csrsPending)
		}
		return ok("approved")
	})
	if err := p.ApproveCertificates(ctx, workers()); err != nil {
		t.Fatal(err)
	}
	ap := h.run.approveCalls()
	if len(ap) != 1 || strings.Join(ap[0], " ") != "oc adm certificate approve csr-a csr-c" {
		t.Fatalf("approve calls: %v", ap)
	}
}

func TestCSRNoPendingJustWaits(t *testing.T) {
	n := 0
	h, p := csrHarness(func(_ int, a []string) (CommandResult, error) {
		if a[1] == "nodes" {
			n++
			if n < 3 {
				return ok(nodesNone)
			}
			return ok(nodesAll)
		}
		return ok(csrsNone)
	})
	if err := p.ApproveCertificates(ctx, workers()); err != nil || len(h.run.approveCalls()) != 0 {
		t.Fatalf("err=%v", err)
	}
}

func TestCSRExpectedGetFailureIsRetried(t *testing.T) {
	n := 0
	_, p := csrHarness(func(_ int, a []string) (CommandResult, error) {
		if a[1] == "nodes" {
			n++
			if n == 1 {
				return fail(1, "The connection to the server api.x:6443 was refused - connection refused")
			}
			return ok(nodesAll)
		}
		return ok(csrsNone)
	})
	if err := p.ApproveCertificates(ctx, workers()); err != nil {
		t.Fatalf("an unreachable API server is expected while nodes join: %v", err)
	}
}

func TestCSRPersistentUnreachableAPIEndsWithTheOcError(t *testing.T) {
	_, p := csrHarness(func(_ int, a []string) (CommandResult, error) {
		return fail(1, "dial tcp: i/o timeout")
	})
	err := p.ApproveCertificates(ctx, workers())
	if !errors.Is(err, ErrTimeout) || !strings.Contains(err.Error(), "i/o timeout") {
		t.Fatalf("the real cause must stay visible: %v", err)
	}
}

func TestCSRUnexpectedGetFailureIsNotMasked(t *testing.T) {
	calls := 0
	_, p := csrHarness(func(_ int, a []string) (CommandResult, error) {
		calls++
		return fail(1, "error: You must be logged in to the server (Unauthorized)")
	})
	err := p.ApproveCertificates(ctx, workers())
	if err == nil || !strings.Contains(err.Error(), "Unauthorized") || errors.Is(err, ErrTimeout) || calls != 1 {
		t.Fatalf("err=%v calls=%d", err, calls)
	}
}

func TestCSRExpectedApproveFailureDoesNotAbort(t *testing.T) {
	n := 0
	_, p := csrHarness(func(_ int, a []string) (CommandResult, error) {
		switch a[1] {
		case "nodes":
			n++
			if n < 2 {
				return ok(nodesNone)
			}
			return ok(nodesAll)
		case "csr":
			return ok(csrsPending)
		}
		return fail(1, `Error from server (NotFound): certificatesigningrequests "csr-a" not found`)
	})
	if err := p.ApproveCertificates(ctx, workers()); err != nil {
		t.Fatalf("NotFound on approve is expected (the machine approver was faster): %v", err)
	}
}

func TestCSRUnexpectedApproveFailureIsFatal(t *testing.T) {
	_, p := csrHarness(func(_ int, a []string) (CommandResult, error) {
		switch a[1] {
		case "nodes":
			return ok(nodesNone)
		case "csr":
			return ok(csrsPending)
		}
		return fail(1, `Error from server (Forbidden): csr is forbidden`)
	})
	err := p.ApproveCertificates(ctx, workers())
	if err == nil || !strings.Contains(err.Error(), "Forbidden") || errors.Is(err, ErrTimeout) {
		t.Fatalf("got %v", err)
	}
}

func TestCSRNotReadyNodeKeepsWaitingAndTimesOut(t *testing.T) {
	_, p := csrHarness(func(_ int, a []string) (CommandResult, error) {
		if a[1] == "nodes" {
			return ok(nodesOneNotReady)
		}
		return ok(csrsNone)
	})
	err := p.ApproveCertificates(ctx, workers())
	if !errors.Is(err, ErrTimeout) || !strings.Contains(err.Error(), "1 of 2 workers") {
		t.Fatalf("got %v", err)
	}
}

func TestCSRBadOutputIsReported(t *testing.T) {
	_, p := csrHarness(func(_ int, a []string) (CommandResult, error) { return ok("not json") })
	if err := p.ApproveCertificates(ctx, workers()); err == nil || !strings.Contains(err.Error(), "parsing") {
		t.Fatalf("got %v", err)
	}
}

func TestCSRRunnerErrorIsReported(t *testing.T) {
	_, p := csrHarness(func(_ int, a []string) (CommandResult, error) {
		return CommandResult{}, errf(`exec: "oc": executable file not found in $PATH`)
	})
	if err := p.ApproveCertificates(ctx, workers()); err == nil || !strings.Contains(err.Error(), "executable file not found") {
		t.Fatalf("got %v", err)
	}
}

func TestNodeNameMatchingDoesNotConfuseWorkers(t *testing.T) {
	ready := map[string]bool{"w10.example.com": true}
	if nodeIsReady(ready, "w1") {
		t.Fatal("w1 must not match w10")
	}
	if !nodeIsReady(ready, "w10") {
		t.Fatal("w10 must match w10.example.com")
	}
}

// ---- the whole workflow -------------------------------------------------------------------

const nodesAllWorkers = `{"items":[
 {"metadata":{"name":"master-0"},"status":{"conditions":[{"type":"Ready","status":"True"}]}},
 {"metadata":{"name":"test-cluster-worker-0"},"status":{"conditions":[{"type":"Ready","status":"True"}]}},
 {"metadata":{"name":"test-cluster-worker-1"},"status":{"conditions":[{"type":"Ready","status":"True"}]}}]}`

func fullHarness() *harness {
	h := newHarness()
	h.run = &fakeRunner{handler: func(_ int, a []string) (CommandResult, error) {
		if a[0] == "get" && a[1] == "nodes" {
			return ok(nodesAllWorkers)
		}
		return ok(csrsNone)
	}}
	return h
}

func TestRunExecutesTheNineStepsInOrder(t *testing.T) {
	h := fullHarness()
	h.pvm.statuses["id-test-cluster-worker-0"] = []string{PVMStatusBuild, PVMStatusShutoff}
	res, err := h.must(t, baseConfig()).Run(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if res.SSHKeyName != "cicd-key" || res.VPC.ID != "vpc-1" || res.Connection.ID != "conn-new" || res.NextHopIP != "10.242.0.10" ||
		res.SecurityGrp.ID != "sg-1" || len(res.Instances) != 2 {
		t.Fatalf("result: %+v", res)
	}
	if len(h.ssh.created) != 1 || len(h.tg.creates) != 1 || len(h.lb.created) != 1 || len(h.routes.created) != 2 ||
		len(h.sg.created) != 1 || len(h.pvm.created) != 2 || len(h.pvm.started) != 1 {
		t.Fatalf("unexpected side effects")
	}
}

func TestRunTwiceIsIdempotent(t *testing.T) {
	h := fullHarness()
	p := h.must(t, baseConfig())
	if _, err := p.Run(ctx); err != nil {
		t.Fatal(err)
	}
	before := [7]int{len(h.ssh.created), len(h.tg.creates), len(h.lb.created), len(h.routes.created), len(h.sg.created), len(h.pvm.created), len(h.pvm.started)}
	h.lb.statuses = []string{"active"}
	if _, err := p.Run(ctx); err != nil {
		t.Fatalf("second run: %v", err)
	}
	after := [7]int{len(h.ssh.created), len(h.tg.creates), len(h.lb.created), len(h.routes.created), len(h.sg.created), len(h.pvm.created), len(h.pvm.started)}
	if before != after {
		t.Fatalf("a re-run created resources: before=%v after=%v", before, after)
	}
}

func TestRunStopsAtFirstFailureAndNamesTheStep(t *testing.T) {
	h := fullHarness()
	h.sg.sgs = nil
	_, err := h.must(t, baseConfig()).Run(ctx)
	if !errors.Is(err, ErrNotFound) || !strings.Contains(err.Error(), "step 6/9 security-group") {
		t.Fatalf("got %v", err)
	}
	if len(h.pvm.created) != 0 {
		t.Fatal("instances must not be created after a failed earlier step")
	}
}

func TestRunRecoversAfterFixingTheFailure(t *testing.T) {
	h := fullHarness()
	good := h.sg.sgs
	h.sg.sgs = nil
	p := h.must(t, baseConfig())
	if _, err := p.Run(ctx); err == nil {
		t.Fatal("expected failure")
	}
	h.sg.sgs = good
	h.lb.statuses = []string{"active"}
	if _, err := p.Run(ctx); err != nil {
		t.Fatalf("retry after the fix failed: %v", err)
	}
	if len(h.tg.creates) != 1 || len(h.lb.created) != 1 || len(h.routes.created) != 2 {
		t.Fatal("the retry must reuse what the first run created")
	}
}

func TestRunHonoursContextCancellation(t *testing.T) {
	h := fullHarness()
	c, cancel := context.WithCancel(ctx)
	cancel()
	if _, err := h.must(t, baseConfig()).Run(c); !errors.Is(err, context.Canceled) {
		t.Fatalf("expected cancellation, got %v", err)
	}
}

// Paul: pvsadm, DHCP server deletion, network deletion and bastion discovery are gone. The Go port
// must not bring them back.
func TestSourcesDoNotReintroduceRetiredBashConcepts(t *testing.T) {
	entries, err := os.ReadDir(".")
	if err != nil {
		t.Fatal(err)
	}
	for _, e := range entries {
		if !strings.HasSuffix(e.Name(), ".go") || strings.HasSuffix(e.Name(), "_test.go") {
			continue
		}
		src, err := os.ReadFile(e.Name())
		if err != nil {
			t.Fatal(err)
		}
		for _, word := range []string{"pvsadm", "dhcp", "bastion", "DeleteNetwork", "DeleteSubnet"} {
			if strings.Contains(strings.ToLower(string(src)), strings.ToLower(word)) {
				t.Errorf("%s mentions %q", e.Name(), word)
			}
		}
	}
}
