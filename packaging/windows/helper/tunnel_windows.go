package main

import (
	"errors"
	"fmt"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/svc"
	"golang.org/x/sys/windows/svc/mgr"
	"golang.zx2c4.com/wireguard/windows/conf"
	"golang.zx2c4.com/wireguard/windows/conf/dpapi"
	"golang.zx2c4.com/wireguard/windows/driver"
	"golang.zx2c4.com/wireguard/windows/services"
	"github.com/Bowyer-Digital/burrow-app/helper/dnsblock"
)

const (
	helperServiceName = "BurrowHelper"
	// Tunnel / adapter name. Not "Burrow": that is the OpenVPN (ovpn-dco)
	// adapter's name, and adapter names must be unique.
	tunnelName        = "Burrow-WireGuard"
	tunnelServiceName = "WireGuardTunnel$" + tunnelName
)

// dataDir is %ProgramData%\Burrow\wireguard, readable only by SYSTEM and
// Administrators. It holds the (DPAPI-encrypted) tunnel config while the
// tunnel runs and WireGuard's log.bin. With create, the directory is
// (re)created and its owner/DACL forced, and it is checked not to be a
// reparse point that redirects elsewhere (same approach as
// wireguard-windows' conf.RootDirectory).
func dataDir(create bool) (string, error) {
	pd, err := windows.KnownFolderPath(windows.FOLDERID_ProgramData, windows.KF_FLAG_DEFAULT)
	if err != nil {
		return "", err
	}
	dir := filepath.Join(pd, "Burrow", "wireguard")
	if !create {
		return dir, nil
	}
	sd, err := windows.SecurityDescriptorFromString("O:SYG:SYD:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)")
	if err != nil {
		return "", err
	}
	sa := &windows.SecurityAttributes{Length: uint32(unsafe.Sizeof(windows.SecurityAttributes{})), SecurityDescriptor: sd}
	if err := os.MkdirAll(filepath.Dir(dir), 0o755); err != nil {
		return "", err
	}
	dir16, err := windows.UTF16PtrFromString(dir)
	if err != nil {
		return "", err
	}
	if err := windows.CreateDirectory(dir16, sa); err != nil && err != windows.ERROR_ALREADY_EXISTS {
		return "", err
	}
	h, err := windows.CreateFile(dir16, windows.READ_CONTROL|windows.WRITE_OWNER|windows.WRITE_DAC,
		windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE|windows.FILE_SHARE_DELETE, nil, windows.OPEN_EXISTING,
		windows.FILE_FLAG_BACKUP_SEMANTICS|windows.FILE_FLAG_OPEN_REPARSE_POINT|windows.FILE_ATTRIBUTE_DIRECTORY, 0)
	if err != nil {
		return "", err
	}
	defer windows.CloseHandle(h)
	var info windows.ByHandleFileInformation
	if err := windows.GetFileInformationByHandle(h, &info); err != nil {
		return "", err
	}
	if info.FileAttributes&windows.FILE_ATTRIBUTE_DIRECTORY == 0 || info.FileAttributes&windows.FILE_ATTRIBUTE_REPARSE_POINT != 0 {
		return "", errors.New("data directory is not a plain directory")
	}
	buf := make([]uint16, windows.MAX_PATH+4)
	n, err := windows.GetFinalPathNameByHandle(h, &buf[0], uint32(len(buf)), 0)
	if err != nil || n >= uint32(len(buf)) {
		return "", fmt.Errorf("cannot resolve data directory: %v", err)
	}
	if !strings.EqualFold(`\\?\`+dir, windows.UTF16ToString(buf[:n])) {
		return "", errors.New("data directory resolves to an unexpected location")
	}
	if err := windows.SetKernelObjectSecurity(h, windows.DACL_SECURITY_INFORMATION|windows.GROUP_SECURITY_INFORMATION|
		windows.OWNER_SECURITY_INFORMATION|windows.PROTECTED_DACL_SECURITY_INFORMATION, sd); err != nil {
		return "", err
	}
	return dir, nil
}

func configPath(dir string) string { return filepath.Join(dir, tunnelName+".conf.dpapi") }

// dnsStatePath remembers the DNS servers the helper restricts lookups to
// (kill switch off), so a restarted helper can put the filters back while
// the tunnel is still up. Same SYSTEM/Administrators-only directory.
func dnsStatePath(dir string) string { return filepath.Join(dir, "dns-protection") }

// protectDNS installs the DNS-only filters and remembers the servers.
func protectDNS(servers []netip.Addr) error {
	if err := dnsblock.EnableDNSOnly(servers); err != nil {
		return err
	}
	if dir, err := dataDir(false); err == nil {
		lines := make([]string, len(servers))
		for i, s := range servers {
			lines[i] = s.String()
		}
		os.WriteFile(dnsStatePath(dir), []byte(strings.Join(lines, "\n")), 0o600)
	}
	return nil
}

// restoreDNSProtection re-installs the filters of a tunnel that is still up
// after the helper restarted (they live only as long as the helper process).
func restoreDNSProtection() error {
	dir, err := dataDir(false)
	if err != nil {
		return err
	}
	data, err := os.ReadFile(dnsStatePath(dir))
	if err != nil {
		return nil // kill switch on, or no DNS: nothing to restore
	}
	var servers []netip.Addr
	for _, line := range strings.Split(strings.TrimSpace(string(data)), "\n") {
		if a, err := netip.ParseAddr(strings.TrimSpace(line)); err == nil {
			servers = append(servers, a)
		}
	}
	if len(servers) == 0 || dnsblock.Enabled() {
		return nil
	}
	return dnsblock.EnableDNSOnly(servers)
}

func exeDir() (string, error) {
	exe, err := os.Executable()
	if err != nil {
		return "", err
	}
	return filepath.Dir(exe), nil
}

// waitState polls the service until it reaches one of the states or the
// timeout passes.
func waitState(s *mgr.Service, timeout time.Duration, states ...svc.State) (svc.Status, error) {
	deadline := time.Now().Add(timeout)
	for {
		st, err := s.Query()
		if err != nil {
			return st, err
		}
		for _, want := range states {
			if st.State == want {
				return st, nil
			}
		}
		if time.Now().After(deadline) {
			return st, fmt.Errorf("service stuck in state %d", st.State)
		}
		time.Sleep(100 * time.Millisecond)
	}
}

// serviceExitError describes why a stopped tunnel service stopped.
func serviceExitError(st svc.Status) error {
	if st.Win32ExitCode == uint32(windows.ERROR_SERVICE_SPECIFIC_ERROR) {
		if st.ServiceSpecificExitCode == 0 {
			return nil
		}
		return services.Error(st.ServiceSpecificExitCode)
	}
	if st.Win32ExitCode != 0 {
		return windows.Errno(st.Win32ExitCode)
	}
	return nil
}

// errorCode maps a tunnel service failure to the app's error codes.
func errorCode(err error) string {
	var se services.Error
	if errors.As(err, &se) {
		switch se {
		case services.ErrorDNSLookup:
			return codeUnreachable
		case services.ErrorLoadConfiguration:
			return codeConfigInvalid
		}
	}
	return codeUnknown
}

// removeTunnel stops and deletes the tunnel service (which also removes the
// wireguard-nt adapter and its firewall rules) and deletes the config.
func removeTunnel() error {
	dnsblock.DisableFirewall()
	defer func() {
		if dir, err := dataDir(false); err == nil {
			os.Remove(configPath(dir))
			os.Remove(dnsStatePath(dir))
		}
	}()
	m, err := mgr.Connect()
	if err != nil {
		return err
	}
	defer m.Disconnect()
	s, err := m.OpenService(tunnelServiceName)
	if err != nil {
		return nil // not installed
	}
	if st, err := s.Query(); err == nil && st.State != svc.Stopped {
		s.Control(svc.Stop)
		waitState(s, 30*time.Second, svc.Stopped)
	}
	err = s.Delete()
	s.Close()
	if err != nil && err != windows.ERROR_SERVICE_MARKED_FOR_DELETE {
		return err
	}
	// Wait for the SCM to really drop it, or CreateService fails next time.
	for i := 0; i < 100; i++ {
		s2, err := m.OpenService(tunnelServiceName)
		if err != nil {
			return nil
		}
		s2.Close()
		time.Sleep(100 * time.Millisecond)
	}
	return errors.New("tunnel service is still marked for deletion")
}

// startTunnel writes the config and runs it as WireGuardTunnel$<name>.
// Returns once the tunnel service reports RUNNING (interface configured).
func startTunnel(c *wgConfig) (string, error) {
	dir, err := exeDir()
	if err != nil {
		return codeUnknown, err
	}
	if _, err := os.Stat(filepath.Join(dir, "wireguard.dll")); err != nil {
		return codeEngineMissing, errors.New("wireguard.dll is missing; please reinstall Burrow")
	}
	if err := removeTunnel(); err != nil {
		return codeUnknown, fmt.Errorf("could not stop the previous tunnel: %w", err)
	}
	data, err := dataDir(true)
	if err != nil {
		return codeUnknown, fmt.Errorf("cannot prepare the configuration directory: %w", err)
	}
	if _, err := conf.FromWgQuick(c.String(), tunnelName); err != nil {
		return codeConfigInvalid, err
	}
	enc, err := dpapi.Encrypt([]byte(c.String()), tunnelName)
	if err != nil {
		return codeUnknown, err
	}
	path := configPath(data)
	if err := os.WriteFile(path, enc, 0o600); err != nil {
		return codeUnknown, err
	}
	exe, _ := os.Executable()
	m, err := mgr.Connect()
	if err != nil {
		return codeUnknown, err
	}
	defer m.Disconnect()
	s, err := m.CreateService(tunnelServiceName, exe, mgr.Config{
		ServiceType:  windows.SERVICE_WIN32_OWN_PROCESS,
		StartType:    mgr.StartManual,
		ErrorControl: mgr.ErrorNormal,
		Dependencies: []string{"Nsi", "TcpIp"},
		DisplayName:  "Burrow WireGuard tunnel",
		Description:  "WireGuard tunnel for Burrow (started and stopped by the Burrow Helper).",
		SidType:      windows.SERVICE_SID_TYPE_UNRESTRICTED,
	}, "/tunnelservice", path)
	if err != nil {
		os.Remove(path)
		return codeUnknown, fmt.Errorf("cannot create the tunnel service: %w", err)
	}
	defer s.Close()
	if err := s.Start(); err != nil {
		removeTunnel()
		return codeUnknown, fmt.Errorf("cannot start the tunnel service: %w", err)
	}
	st, err := waitState(s, 30*time.Second, svc.Running, svc.Stopped)
	if err == nil && st.State == svc.Running {
		return "", nil
	}
	if err == nil {
		err = serviceExitError(st)
		if err == nil {
			err = errors.New("the tunnel service stopped")
		}
	}
	code := errorCode(err)
	removeTunnel()
	return code, err
}

type tunnelStatus struct {
	running   bool
	state     string
	handshake time.Time
	rx, tx    uint64
	err       error
}

func queryTunnel() tunnelStatus {
	m, err := mgr.Connect()
	if err != nil {
		return tunnelStatus{err: err}
	}
	defer m.Disconnect()
	s, err := m.OpenService(tunnelServiceName)
	if err != nil {
		return tunnelStatus{state: "absent"}
	}
	defer s.Close()
	st, err := s.Query()
	if err != nil {
		return tunnelStatus{err: err}
	}
	switch st.State {
	case svc.Stopped:
		return tunnelStatus{state: "stopped", err: serviceExitError(st)}
	case svc.StopPending:
		return tunnelStatus{state: "stopping"}
	}
	ts := tunnelStatus{running: true, state: "running"}
	if st.State == svc.StartPending {
		ts.state = "starting"
	}
	adapter, err := driver.OpenAdapter(tunnelName)
	if err != nil {
		return ts
	}
	defer adapter.Close()
	iface, err := adapter.Configuration()
	if err != nil {
		return ts
	}
	var p *driver.Peer
	for i := uint32(0); i < iface.PeerCount; i++ {
		if p == nil {
			p = iface.FirstPeer()
		} else {
			p = p.NextPeer()
		}
		ts.rx += p.RxBytes
		ts.tx += p.TxBytes
		if p.LastHandshake != 0 {
			// FILETIME: 100 ns intervals since 1601-01-01.
			hs := time.Unix(0, int64(p.LastHandshake-116444736000000000)*100)
			if hs.After(ts.handshake) {
				ts.handshake = hs
			}
		}
	}
	return ts
}

func uninstallDriver() {
	dir, err := exeDir()
	if err != nil {
		return
	}
	if _, err := os.Stat(filepath.Join(dir, "wireguard.dll")); err != nil {
		return
	}
	// Removes the driver only when no WireGuard adapters exist (another
	// WireGuard app's tunnels keep it), and it is reinstalled on demand.
	driver.Uninstall()
}
