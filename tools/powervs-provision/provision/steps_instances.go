package provision

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
)

// WorkerName is the instance name of worker i, the pattern the upstream Terraform uses.
func (p *Provisioner) WorkerName(i int) string {
	return fmt.Sprintf("%s-worker-%d", p.cfg.ClusterName, i)
}

// EnsureInstances step 7. Missing workers are created with the Ignition user data of
// RenderUserData; existing ones are kept (never replaced). It returns all workers in index order.
func (p *Provisioner) EnsureInstances(ctx context.Context, sshKeyName string) ([]PVMInstance, error) {
	if sshKeyName == "" {
		return nil, fmt.Errorf("%w: SSH key name is empty", ErrInvalidInput)
	}
	ignIP, err := IgnitionIP(p.cfg.PowerVSCIDR)
	if err != nil {
		return nil, err
	}
	existing, err := retryValue(ctx, p.deps.Retry, func() ([]PVMInstance, error) { return p.deps.Instances.List(ctx) })
	if err != nil {
		return nil, fmt.Errorf("listing PVM instances: %w", err)
	}
	byName := map[string]PVMInstance{}
	for _, in := range existing {
		byName[in.Name] = in
	}
	out := make([]PVMInstance, 0, p.cfg.Workers.Count)
	w := p.cfg.Workers
	for i := 0; i < w.Count; i++ {
		name := p.WorkerName(i)
		if in, ok := byName[name]; ok {
			p.log.Info("instance already exists", "name", name, "id", in.ID, "status", in.Status)
			out = append(out, in)
			continue
		}
		userData, err := RenderUserData(ignIP, name)
		if err != nil {
			return nil, err
		}
		spec := PVMInstanceSpec{
			Name: name, ImageID: w.ImageID, NetworkID: w.NetworkID, KeyName: sshKeyName,
			SysType: w.SysType, ProcType: w.ProcType, Memory: w.Memory, Processors: w.Processors,
			StorageType: w.StorageType, UserData: userData,
		}
		in, err := retryValue(ctx, p.deps.Retry, func() (PVMInstance, error) { return p.deps.Instances.Create(ctx, spec) })
		if err != nil {
			return nil, fmt.Errorf("creating instance %s: %w", name, err)
		}
		p.log.Info("instance created", "name", name, "id", in.ID)
		out = append(out, in)
	}
	return out, nil
}

// StartInstances step 8. Each instance is read; ACTIVE ones are left alone, SHUTOFF ones are started,
// ones still building are waited for, ERROR is fatal. Every instance must end up ACTIVE.
func (p *Provisioner) StartInstances(ctx context.Context, instances []PVMInstance) ([]PVMInstance, error) {
	out := make([]PVMInstance, 0, len(instances))
	for _, in := range instances {
		started := false
		var final PVMInstance
		err := p.deps.Poll.Do(ctx, func() error {
			cur, err := p.deps.Instances.Get(ctx, in.ID)
			if err != nil {
				return err
			}
			switch cur.Status {
			case PVMStatusActive:
				final = cur
				return nil
			case PVMStatusError:
				return fmt.Errorf("instance %s is in state %s", cur.Name, cur.Status)
			case PVMStatusShutoff:
				if !started {
					if err := p.deps.Instances.Start(ctx, cur.ID); err != nil {
						return fmt.Errorf("starting instance %s: %w", cur.Name, err)
					}
					started = true
					p.log.Info("instance start requested", "name", cur.Name)
				}
			}
			return Transient(fmt.Errorf("instance %s is %s", cur.Name, cur.Status))
		})
		if err != nil {
			return out, fmt.Errorf("instance %s did not become %s: %w", in.Name, PVMStatusActive, err)
		}
		out = append(out, final)
	}
	return out, nil
}

// Messages of oc that are expected while nodes join and are not failures of the workflow.
var (
	expectedGetErrors     = []string{"connection refused", "i/o timeout", "tls handshake timeout", "eof", "serviceunavailable", "service unavailable", "unable to connect", "context deadline exceeded"}
	expectedApproveErrors = []string{"notfound", "not found", "already approved", "already been approved", "the object has been modified"}
)

func matchesAny(s string, subs []string) bool {
	s = strings.ToLower(s)
	for _, sub := range subs {
		if strings.Contains(s, sub) {
			return true
		}
	}
	return false
}

type csrList struct {
	Items []struct {
		Metadata struct {
			Name string `json:"name"`
		} `json:"metadata"`
		Status struct {
			Conditions []struct {
				Type string `json:"type"`
			} `json:"conditions"`
		} `json:"status"`
	} `json:"items"`
}

type nodeList struct {
	Items []struct {
		Metadata struct {
			Name string `json:"name"`
		} `json:"metadata"`
		Status struct {
			Conditions []struct {
				Type   string `json:"type"`
				Status string `json:"status"`
			} `json:"conditions"`
		} `json:"status"`
	} `json:"items"`
}

// pendingCSRs returns the names of the CSRs without any condition (neither approved nor denied).
func pendingCSRs(data string) ([]string, error) {
	var l csrList
	if err := json.Unmarshal([]byte(data), &l); err != nil {
		return nil, fmt.Errorf("parsing oc get csr output: %w", err)
	}
	var names []string
	for _, it := range l.Items {
		if len(it.Status.Conditions) == 0 {
			names = append(names, it.Metadata.Name)
		}
	}
	return names, nil
}

// readyNodes returns the set of Ready node names.
func readyNodes(data string) (map[string]bool, error) {
	var l nodeList
	if err := json.Unmarshal([]byte(data), &l); err != nil {
		return nil, fmt.Errorf("parsing oc get nodes output: %w", err)
	}
	ready := map[string]bool{}
	for _, n := range l.Items {
		for _, c := range n.Status.Conditions {
			if c.Type == "Ready" && c.Status == "True" {
				ready[n.Metadata.Name] = true
			}
		}
	}
	return ready, nil
}

func nodeIsReady(ready map[string]bool, instance string) bool {
	for n := range ready {
		if n == instance || strings.HasPrefix(n, instance+".") {
			return true
		}
	}
	return false
}

// ApproveCertificates step 9. Until every worker is a Ready node it repeatedly lists the CSRs and
// approves the pending ones with `oc adm certificate approve`.
//
// Expected, retried failures: `oc get` failing while the API server is unreachable, and the approve
// call reporting NotFound / already approved (another approver or the machine approver was faster).
// A command that cannot be started, unparsable output, any other oc error that persists until the
// poll is exhausted, and running out of attempts are reported: the last oc error is part of the
// returned error, so a genuine failure is never hidden.
func (p *Provisioner) ApproveCertificates(ctx context.Context, instances []PVMInstance) error {
	err := p.deps.CSRPoll.Do(ctx, func() error {
		nodes, err := p.oc(ctx, "get", "nodes", "-o", "json")
		if err != nil {
			return err
		}
		ready, perr := readyNodes(nodes)
		if perr != nil {
			return perr
		}
		missing := 0
		for _, in := range instances {
			if !nodeIsReady(ready, in.Name) {
				missing++
			}
		}
		if missing == 0 {
			return nil
		}

		csrs, err := p.oc(ctx, "get", "csr", "-o", "json")
		if err != nil {
			return err
		}
		pending, perr := pendingCSRs(csrs)
		if perr != nil {
			return perr
		}
		if len(pending) > 0 {
			args := append([]string{"adm", "certificate", "approve"}, pending...)
			res, rerr := p.deps.Runner.Run(ctx, "oc", args...)
			if rerr != nil {
				return rerr
			}
			if res.ExitCode != 0 {
				msg := strings.TrimSpace(res.Stderr + " " + res.Stdout)
				if !matchesAny(msg, expectedApproveErrors) {
					return fmt.Errorf("oc adm certificate approve failed (exit %d): %s", res.ExitCode, trim(msg))
				}
				p.log.Info("approve reported an expected condition", "detail", trim(msg))
			} else {
				p.log.Info("certificates approved", "count", len(pending))
			}
		}
		return Transient(fmt.Errorf("%d of %d workers are not Ready yet", missing, len(instances)))
	})
	if err != nil && errors.Is(err, ErrRetriesExhausted) {
		return fmt.Errorf("%w: %w", ErrTimeout, err)
	}
	return err
}

// oc runs an oc read command. A non-zero exit whose message looks like an unreachable API server is
// transient (retried); any other non-zero exit is permanent and returned at once.
func (p *Provisioner) oc(ctx context.Context, args ...string) (string, error) {
	res, err := p.deps.Runner.Run(ctx, "oc", args...)
	if err != nil {
		return "", fmt.Errorf("running oc %s: %w", args[0], err)
	}
	if res.ExitCode != 0 {
		msg := strings.TrimSpace(res.Stderr + " " + res.Stdout)
		e := fmt.Errorf("oc %s failed (exit %d): %s", strings.Join(args[:2], " "), res.ExitCode, trim(msg))
		if matchesAny(msg, expectedGetErrors) {
			p.log.Info("oc is not reachable yet, retrying", "detail", trim(msg))
			return "", Transient(e)
		}
		return "", e
	}
	return res.Stdout, nil
}

func trim(s string) string {
	if len(s) > 500 {
		return s[:500] + "..."
	}
	return s
}
