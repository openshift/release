package provision

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/netip"
)

// ethtoolDispatcher is the NetworkManager dispatcher script of upstream templates/worker.ign
// (ocp4-upi-compute-powervs, main): it turns checksum offload off on env2 and restarts
// NetworkManager-wait-online when it failed.
const ethtoolDispatcher = `if [[ "$2" == "up" && "${1}" == "env2" ]]
then
echo "multi-arch-installer: turning off tx-checksumming"
/sbin/ethtool --offload env2 tx-checksumming off
ethtool --show-offload env2 | grep check
/sbin/ethtool --offload env2 rx-checksumming off
fi
if systemctl is-failed NetworkManager-wait-online
then
echo "multi-arch-installer: restarting wait-online"
systemctl restart NetworkManager-wait-online
fi
`

// IgnitionIP is the address of the Ignition server: the 3rd host of the machine CIDR, the same rule
// as `cidrhost(var.powervs_machine_cidr, 3)` in the upstream main.tf.
func IgnitionIP(machineCIDR string) (string, error) {
	p, err := netip.ParsePrefix(machineCIDR)
	if err != nil || !p.Addr().Is4() {
		return "", fmt.Errorf("%w: machine CIDR %q", ErrInvalidInput, machineCIDR)
	}
	a := p.Masked().Addr()
	for i := 0; i < 3; i++ {
		a = a.Next()
	}
	if !p.Contains(a) {
		return "", fmt.Errorf("%w: %s has no host number 3", ErrInvalidInput, machineCIDR)
	}
	return a.String(), nil
}

func dataURL(content string) string {
	return "data:text/plain;base64," + base64.StdEncoding.EncodeToString([]byte(content))
}

// RenderIgnition returns the Ignition v3.4.0 document PowerVS hands to the worker as cloud-init
// user data. It mirrors upstream templates/worker.ign: it merges the worker Ignition served at
// http://<ignitionIP>:8080/ignition/worker.ign, sets the hostname and installs the ethtool
// dispatcher. The document is built from Go values, so it is always valid JSON.
func RenderIgnition(ignitionIP, hostname string) ([]byte, error) {
	if _, err := netip.ParseAddr(ignitionIP); err != nil {
		return nil, fmt.Errorf("%w: ignition IP %q", ErrInvalidInput, ignitionIP)
	}
	if hostname == "" {
		return nil, fmt.Errorf("%w: hostname is empty", ErrInvalidInput)
	}
	type obj = map[string]any
	doc := obj{
		"ignition": obj{
			"version": "3.4.0",
			"config": obj{"merge": []obj{
				{"source": fmt.Sprintf("http://%s:8080/ignition/worker.ign", ignitionIP)},
			}},
		},
		"systemd": obj{"units": []obj{{
			"name":     "afterburn-hostname.service",
			"enabled":  true,
			"contents": "[Unit]\nDescription=Afterburn Hostname\nBefore=network-online.target\nAfter=NetworkManager-wait-online.service\nBefore=node-valid-hostname.service\n[Service]\nExecStart=/usr/bin/afterburn --provider powervs --hostname=/etc/hostname\nType=oneshot\n[Install]\nWantedBy=network-online.target",
		}}},
		"storage": obj{"files": []obj{
			{"path": "/etc/hostname", "mode": 420, "contents": obj{"source": dataURL(hostname)}},
			{"path": "/etc/NetworkManager/dispatcher.d/20-ethtool", "mode": 493, "contents": obj{"source": dataURL(ethtoolDispatcher)}},
		}},
	}
	return json.Marshal(doc)
}

// RenderUserData returns the value for PVMInstanceSpec.UserData: the Ignition document, base64
// encoded as the PowerVS API expects (upstream: pi_user_data = base64encode(templatefile(...))).
func RenderUserData(ignitionIP, hostname string) (string, error) {
	doc, err := RenderIgnition(ignitionIP, hostname)
	if err != nil {
		return "", err
	}
	return base64.StdEncoding.EncodeToString(doc), nil
}
