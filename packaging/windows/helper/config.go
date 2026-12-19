package main

import (
	"bufio"
	"encoding/base64"
	"errors"
	"fmt"
	"net/netip"
	"regexp"
	"strconv"
	"strings"
)

// The helper runs as LocalSystem and accepts requests from unprivileged
// users, so the config is parsed against a strict grammar and a canonical
// config is rebuilt from the parsed values. Burrow imports arbitrary
// wg-quick files, so the grammar covers what a client config needs
// (several peers, PresharedKey, MTU, ListenPort, DNS search domains), but
// the tunnel service never sees PreUp/PostUp/PreDown/PostDown, Table,
// FwMark, SaveConfig or anything else. The app strips those on import and
// tells the user; the helper rejects them if they arrive anyway.

const (
	maxConfigBytes = 65536
	maxPeers       = 64
)

type wgPeer struct {
	PublicKey    string
	PresharedKey string
	Endpoint     string // "" = none (peer connects to us)
	AllowedIPs   []netip.Prefix
	Keepalive    int // -1 = not set
}

type wgConfig struct {
	PrivateKey string
	Addresses  []netip.Prefix
	DNS        []netip.Addr
	DNSSearch  []string
	MTU        int // 0 = not set
	ListenPort int // 0 = not set
	Peers      []*wgPeer
}

var (
	reKV   = regexp.MustCompile(`^([A-Za-z]+)[ \t]*=[ \t]*(.*)$`)
	reHost = regexp.MustCompile(`^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$`)
)

type configError struct{ msg string }

func (e *configError) Error() string { return "config rejected: " + e.msg }

func reject(format string, a ...any) error { return &configError{fmt.Sprintf(format, a...)} }

func parseKey(v string) (string, bool) {
	b, err := base64.StdEncoding.DecodeString(v)
	if err != nil || len(b) != 32 || base64.StdEncoding.EncodeToString(b) != v {
		return "", false
	}
	return v, true
}

func splitList(v string) ([]string, bool) {
	var out []string
	for _, item := range strings.Split(v, ",") {
		item = strings.TrimSpace(item)
		if item == "" {
			return nil, false
		}
		out = append(out, item)
	}
	return out, len(out) > 0
}

func parsePrefixes(v string) ([]netip.Prefix, bool) {
	items, ok := splitList(v)
	if !ok {
		return nil, false
	}
	var out []netip.Prefix
	for _, item := range items {
		if !strings.Contains(item, "/") {
			a, err := netip.ParseAddr(item)
			if err != nil || a.Zone() != "" {
				return nil, false
			}
			out = append(out, netip.PrefixFrom(a, a.BitLen()))
			continue
		}
		p, err := netip.ParsePrefix(item)
		if err != nil || p.Addr().Zone() != "" {
			return nil, false
		}
		out = append(out, p)
	}
	return out, true
}

func parseInt(v string, min, max int) (int, bool) {
	n, err := strconv.Atoi(v)
	return n, err == nil && n >= min && n <= max && strconv.Itoa(n) == v
}

func validEndpoint(v string) bool {
	if len(v) > 260 {
		return false
	}
	if ap, err := netip.ParseAddrPort(v); err == nil {
		return ap.Port() != 0 && ap.Addr().Zone() == "" && (ap.Addr().Is4() || strings.HasPrefix(v, "["))
	}
	i := strings.LastIndexByte(v, ':')
	if i <= 0 {
		return false
	}
	if _, ok := parseInt(v[i+1:], 1, 65535); !ok {
		return false
	}
	return reHost.MatchString(v[:i])
}

// parseConfig validates text and returns the parsed config. Blank lines and
// whole-line comments (# or ;) are skipped.
func parseConfig(text string) (*wgConfig, error) {
	if len(text) > maxConfigBytes {
		return nil, reject("larger than %d bytes", maxConfigBytes)
	}
	if strings.ContainsRune(text, 0) {
		return nil, reject("contains NUL bytes")
	}
	c := &wgConfig{}
	var peer *wgPeer
	section := ""
	interfaces := 0
	seen := map[string]bool{}
	sc := bufio.NewScanner(strings.NewReader(text))
	sc.Buffer(make([]byte, 4096), 4096)
	lineno := 0
	for sc.Scan() {
		lineno++
		line := strings.TrimSpace(strings.TrimSuffix(sc.Text(), "\r"))
		if line == "" || strings.HasPrefix(line, "#") || strings.HasPrefix(line, ";") {
			continue
		}
		switch strings.ToLower(line) {
		case "[interface]":
			if interfaces > 0 || len(c.Peers) > 0 {
				return nil, reject("[Interface] must come first and only once (line %d)", lineno)
			}
			interfaces, section = 1, "interface"
			continue
		case "[peer]":
			if interfaces != 1 {
				return nil, reject("[Peer] before [Interface] (line %d)", lineno)
			}
			if len(c.Peers) >= maxPeers {
				return nil, reject("more than %d peers", maxPeers)
			}
			peer = &wgPeer{Keepalive: -1}
			c.Peers = append(c.Peers, peer)
			section = "peer"
			for k := range seen {
				if strings.HasPrefix(k, "peer.") {
					delete(seen, k)
				}
			}
			continue
		}
		if section == "" {
			return nil, reject("text outside a section (line %d)", lineno)
		}
		m := reKV.FindStringSubmatch(line)
		if m == nil {
			return nil, reject("unrecognised line %d", lineno)
		}
		// wg-quick keys are case-insensitive.
		key, value := strings.ToLower(m[1]), strings.TrimSpace(m[2])
		if seen[section+"."+key] && key != "address" && key != "dns" && key != "allowedips" {
			return nil, reject("duplicate %s (line %d)", m[1], lineno)
		}
		seen[section+"."+key] = true
		ok := false
		switch section + "." + key {
		case "interface.privatekey":
			c.PrivateKey, ok = parseKey(value)
		case "interface.address":
			var ps []netip.Prefix
			ps, ok = parsePrefixes(value)
			c.Addresses = append(c.Addresses, ps...)
		case "interface.dns":
			var items []string
			items, ok = splitList(value)
			for _, item := range items {
				if a, err := netip.ParseAddr(item); err == nil && a.Zone() == "" {
					c.DNS = append(c.DNS, a)
				} else if len(item) <= 253 && reHost.MatchString(item) {
					c.DNSSearch = append(c.DNSSearch, item)
				} else {
					ok = false
					break
				}
			}
		case "interface.mtu":
			c.MTU, ok = parseInt(value, 576, 65535)
		case "interface.listenport":
			c.ListenPort, ok = parseInt(value, 1, 65535)
		case "peer.publickey":
			peer.PublicKey, ok = parseKey(value)
		case "peer.presharedkey":
			peer.PresharedKey, ok = parseKey(value)
		case "peer.endpoint":
			ok = validEndpoint(value)
			peer.Endpoint = value
		case "peer.allowedips":
			var ps []netip.Prefix
			ps, ok = parsePrefixes(value)
			peer.AllowedIPs = append(peer.AllowedIPs, ps...)
		case "peer.persistentkeepalive":
			if value == "off" {
				peer.Keepalive, ok = 0, true
			} else {
				peer.Keepalive, ok = parseInt(value, 0, 65535)
			}
		default:
			// The key is a plain [A-Za-z]+ word; never echo the value.
			return nil, reject("key not allowed in %s section: %s (line %d)", section, m[1], lineno)
		}
		if !ok {
			return nil, reject("invalid %s (line %d)", m[1], lineno)
		}
	}
	if err := sc.Err(); err != nil {
		return nil, reject("line %d too long", lineno+1)
	}
	if c.PrivateKey == "" || len(c.Addresses) == 0 {
		return nil, reject("[Interface] needs PrivateKey and Address")
	}
	if len(c.Peers) == 0 {
		return nil, reject("at least one [Peer] is required")
	}
	keys := map[string]bool{}
	for i, p := range c.Peers {
		if p.PublicKey == "" {
			return nil, reject("[Peer] %d needs a PublicKey", i+1)
		}
		if keys[p.PublicKey] {
			return nil, reject("[Peer] %d repeats another peer's PublicKey", i+1)
		}
		keys[p.PublicKey] = true
	}
	return c, nil
}

// hasDefaultRoute reports whether any peer routes all IPv4 or IPv6 traffic.
func (c *wgConfig) hasDefaultRoute() bool {
	for _, p := range c.Peers {
		for _, a := range p.AllowedIPs {
			if a.Bits() == 0 {
				return true
			}
		}
	}
	return false
}

// applyKillSwitch decides between wireguard-windows' two behaviours.
//
// With exactly one peer whose AllowedIPs contain a /0, the tunnel service
// installs WFP filters that block all traffic outside the tunnel (and DNS to
// anything but the tunnel's servers) while it runs: that is the kill switch.
// Without the kill switch the /0 routes are replaced by two /1 halves each,
// which route the same traffic through the tunnel but leave LAN access and
// non-tunnel traffic unblocked (the documented wireguard-windows way to opt
// out). Configs with several peers or no /0 never get the WFP block.
func (c *wgConfig) applyKillSwitch(on bool) {
	if on {
		return
	}
	for _, p := range c.Peers {
		var out []netip.Prefix
		for _, a := range p.AllowedIPs {
			switch {
			case a.Bits() == 0 && a.Addr().Is4():
				out = append(out, netip.MustParsePrefix("0.0.0.0/1"), netip.MustParsePrefix("128.0.0.0/1"))
			case a.Bits() == 0 && a.Addr().Is6():
				out = append(out, netip.MustParsePrefix("::/1"), netip.MustParsePrefix("8000::/1"))
			default:
				out = append(out, a)
			}
		}
		p.AllowedIPs = out
	}
}

func joinPrefixes(ps []netip.Prefix) string {
	s := make([]string, len(ps))
	for i, p := range ps {
		s[i] = p.String()
	}
	return strings.Join(s, ", ")
}

// String renders the canonical wg-quick config handed to the tunnel service.
func (c *wgConfig) String() string {
	var b strings.Builder
	b.WriteString("[Interface]\n")
	b.WriteString("PrivateKey = " + c.PrivateKey + "\n")
	if c.ListenPort > 0 {
		b.WriteString("ListenPort = " + strconv.Itoa(c.ListenPort) + "\n")
	}
	b.WriteString("Address = " + joinPrefixes(c.Addresses) + "\n")
	if len(c.DNS) > 0 || len(c.DNSSearch) > 0 {
		var s []string
		for _, a := range c.DNS {
			s = append(s, a.String())
		}
		s = append(s, c.DNSSearch...)
		b.WriteString("DNS = " + strings.Join(s, ", ") + "\n")
	}
	if c.MTU > 0 {
		b.WriteString("MTU = " + strconv.Itoa(c.MTU) + "\n")
	}
	for _, p := range c.Peers {
		b.WriteString("\n[Peer]\n")
		b.WriteString("PublicKey = " + p.PublicKey + "\n")
		if p.PresharedKey != "" {
			b.WriteString("PresharedKey = " + p.PresharedKey + "\n")
		}
		if len(p.AllowedIPs) > 0 {
			b.WriteString("AllowedIPs = " + joinPrefixes(p.AllowedIPs) + "\n")
		}
		if p.Endpoint != "" {
			b.WriteString("Endpoint = " + p.Endpoint + "\n")
		}
		if p.Keepalive >= 0 {
			b.WriteString("PersistentKeepalive = " + strconv.Itoa(p.Keepalive) + "\n")
		}
	}
	return b.String()
}

func isConfigError(err error) bool {
	var ce *configError
	return errors.As(err, &ce)
}
