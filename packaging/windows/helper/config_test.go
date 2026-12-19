package main

import (
	"strings"
	"testing"
)

const goodConfig = `[Interface]
PrivateKey = yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk=
Address = 10.100.0.2/32, fd00:100::2/128
DNS = 10.100.0.1, fd00:100::1

[Peer]
PublicKey = xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg=
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = 136.244.76.164:51820
PersistentKeepalive = 25
`

const otherKey = "HIgo9xNzJMWLKASShiTqIybxZ0U3wGLiUeJ1PKf8ykw="

func TestAcceptsCanonicalConfig(t *testing.T) {
	c, err := parseConfig(goodConfig)
	if err != nil {
		t.Fatal(err)
	}
	c.applyKillSwitch(true)
	if got := c.String(); got != goodConfig {
		t.Fatalf("canonical config differs:\n%s", got)
	}
	for _, ep := range []string{"[2001:19f0:7400:128c:5400:7ff:fe1f:c1b1]:51820", "vpn.example.com:51820"} {
		if _, err := parseConfig(strings.Replace(goodConfig, "136.244.76.164:51820", ep, 1)); err != nil {
			t.Errorf("%s: %v", ep, err)
		}
	}
	noDNS := strings.Replace(goodConfig, "DNS = 10.100.0.1, fd00:100::1\n", "", 1)
	if _, err := parseConfig(strings.ReplaceAll(noDNS, "\n", "\r\n")); err != nil {
		t.Error(err)
	}
}

func TestAcceptsTypicalProviderConfig(t *testing.T) {
	text := `# exported from a router
[Interface]
PrivateKey = yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk=
ListenPort = 51821
Address = 10.0.0.2/24
Address = fd00::2/64
DNS = 1.1.1.1, corp.example
MTU = 1420

[Peer]
PublicKey = xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg=
PresharedKey = ` + otherKey + `
AllowedIPs = 10.0.0.0/24
AllowedIPs = 192.168.1.0/24
Endpoint = vpn.example.com:51820

[peer]
publickey = ` + otherKey + `
allowedips = 10.9.0.0/16
`
	c, err := parseConfig(text)
	if err != nil {
		t.Fatal(err)
	}
	if len(c.Peers) != 2 || len(c.Addresses) != 2 || len(c.Peers[0].AllowedIPs) != 2 {
		t.Fatalf("parsed wrongly: %+v", c)
	}
	if c.hasDefaultRoute() {
		t.Error("split tunnel reported as full tunnel")
	}
	out := c.String()
	for _, want := range []string{"ListenPort = 51821\n", "MTU = 1420\n", "DNS = 1.1.1.1, corp.example\n", "PresharedKey = " + otherKey + "\n"} {
		if !strings.Contains(out, want) {
			t.Errorf("missing %q in\n%s", want, out)
		}
	}
	if _, err := parseConfig(out); err != nil {
		t.Errorf("canonical output does not parse again: %v", err)
	}
}

func TestKillSwitchOffSplitsDefaultRoutes(t *testing.T) {
	c, err := parseConfig(goodConfig)
	if err != nil {
		t.Fatal(err)
	}
	if !c.hasDefaultRoute() {
		t.Fatal("full tunnel not detected")
	}
	c.applyKillSwitch(false)
	if !strings.Contains(c.String(), "AllowedIPs = 0.0.0.0/1, 128.0.0.0/1, ::/1, 8000::/1\n") {
		t.Fatalf("unexpected:\n%s", c.String())
	}
}

func TestRejects(t *testing.T) {
	iface := func(extra string) string {
		return strings.Replace(goodConfig, "DNS = ", extra+"\nDNS = ", 1)
	}
	peer := func(extra string) string { return goodConfig + extra + "\n" }
	cases := map[string]string{
		"PreUp":          iface("PreUp = calc.exe"),
		"PostUp":         iface("PostUp = calc.exe"),
		"PreDown":        iface("PreDown = calc.exe"),
		"PostDown":       iface("PostDown = calc.exe"),
		"lowercase hook": iface("postup = calc.exe"),
		"Table":          iface("Table = off"),
		"FwMark":         iface("FwMark = 51820"),
		"SaveConfig":     iface("SaveConfig = true"),
		"peer PostUp":    peer("PostUp = calc.exe"),
		"same peer key":  peer("[Peer]\nPublicKey = xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg="),
		"peer no key":    peer("[Peer]\nAllowedIPs = 10.0.0.0/8"),
		"second iface":   peer("[Interface]"),
		"duplicate":      peer("PersistentKeepalive = 30"),
		"bad MTU":        iface("MTU = 10"),
		"bad key":        strings.Replace(goodConfig, "yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk=", "short", 1),
		"bad endpoint":   strings.Replace(goodConfig, "136.244.76.164:51820", "1.2.3.4:51820 & calc", 1),
		"bad port":       strings.Replace(goodConfig, "136.244.76.164:51820", "1.2.3.4:70000", 1),
		"no port":        strings.Replace(goodConfig, "136.244.76.164:51820", "1.2.3.4", 1),
		"bad cidr":       strings.Replace(goodConfig, "0.0.0.0/0, ::/0", "0.0.0.0/33", 1),
		"trailing comma": strings.Replace(goodConfig, "0.0.0.0/0, ::/0", "0.0.0.0/0,", 1),
		"bad dns":        strings.Replace(goodConfig, "10.100.0.1, fd00:100::1", "dns example", 1),
		"inline comment": strings.Replace(goodConfig, "PersistentKeepalive = 25", "PersistentKeepalive = 25 # hi", 1),
		"no peer":        strings.Split(goodConfig, "[Peer]")[0],
		"nul":            goodConfig + "\x00",
		"huge":           goodConfig + strings.Repeat("\n", maxConfigBytes),
		"long line":      goodConfig + strings.Repeat("a", 5000) + "\n",
		"outside":        "Foo = bar\n" + goodConfig,
	}
	for name, text := range cases {
		if _, err := parseConfig(text); err == nil || !isConfigError(err) {
			t.Errorf("%s: accepted (err %v)", name, err)
		}
	}
}
