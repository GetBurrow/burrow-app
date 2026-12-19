// Burrow addition to the vendored wireguard-windows firewall package
// (tunnel/firewall at v1.1.1, MIT, see COPYING).

package dnsblock

import (
	"errors"
	"net/netip"
)

// EnableDNSOnly installs, in its own dynamic WFP session, only the DNS
// filters wireguard-windows uses with its kill switch: DNS (port 53, UDP and
// TCP, IPv4 and IPv6) may go to the given servers only. All other traffic
// is untouched (LAN access, non-tunnel routes).
//
// wireguard-windows installs these filters only together with its full kill
// switch, so with the kill switch off Windows would also ask the network's
// own DNS server (the router / ISP) and leak lookups. The filters go away
// with DisableFirewall or when this process exits.
func EnableDNSOnly(servers []netip.Addr) error {
	if len(servers) == 0 {
		return errors.New("no DNS servers to allow")
	}
	if wfpSession != 0 {
		return errors.New("DNS protection is already enabled")
	}
	session, err := createWfpSession()
	if err != nil {
		return wrapErr(err)
	}
	err = runTransaction(session, func(session uintptr) error {
		baseObjects, err := registerBaseObjects(session)
		if err != nil {
			return wrapErr(err)
		}
		return blockDNS(servers, session, baseObjects, 15, 14)
	})
	if err != nil {
		fwpmEngineClose0(session)
		return wrapErr(err)
	}
	wfpSession = session
	return nil
}

// Enabled reports whether the DNS filters are installed.
func Enabled() bool { return wfpSession != 0 }
