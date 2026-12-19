// Burrow helper: a small LocalSystem service that lets the unprivileged
// Burrow app run WireGuard tunnels.
//
//	burrow-helper.exe /service                  helper service (pipe server)
//	burrow-helper.exe /tunnelservice <conf>     tunnel service (WireGuard)
//	burrow-helper.exe /cleanup                  stop + delete the tunnel (installer, upgrades)
//	burrow-helper.exe /uninstall                /cleanup + remove the WireGuard driver if unused
//
// The tunnel itself is WireGuard for Windows' own tunnel service code
// (golang.zx2c4.com/wireguard/windows/tunnel, what tunnel.dll from
// embeddable-dll-service wraps) linked into this binary, driving the official
// signed wireguard.dll (wireguard-nt) shipped next to it.
package main

import (
	"fmt"
	"log"
	"os"
	"path/filepath"
	"strings"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/svc"
	"golang.zx2c4.com/wireguard/windows/conf"
	"golang.zx2c4.com/wireguard/windows/tunnel"
)

func fatal(format string, a ...any) {
	fmt.Fprintf(os.Stderr, "burrow-helper: "+format+"\n", a...)
	os.Exit(1)
}

func main() {
	if len(os.Args) < 2 {
		fatal("usage: /service | /tunnelservice <conf> | /cleanup | /uninstall")
	}
	switch os.Args[1] {
	case "/service":
		if isSvc, err := svc.IsWindowsService(); err != nil || !isSvc {
			fatal("/service must be started by the service manager")
		}
		openLog()
		if err := svc.Run(helperServiceName, &helperService{}); err != nil {
			fatal("%v", err)
		}
	case "/tunnelservice":
		if len(os.Args) != 3 {
			fatal("usage: /tunnelservice <conf>")
		}
		path := os.Args[2]
		// Only configs from our own locked-down directory.
		dir, err := dataDir(false)
		if err != nil || !strings.EqualFold(filepath.Dir(path), dir) {
			fatal("configuration outside %s", dir)
		}
		// Same as WireGuardTunnelService() in tunnel.dll.
		conf.PresetRootDirectory(dir)
		tunnel.UseFixedGUIDInsteadOfDeterministic = true
		if err := tunnel.Run(path); err != nil {
			fatal("%v", err)
		}
	case "/cleanup", "/uninstall":
		if !windows.GetCurrentProcessToken().IsElevated() {
			fatal("must run as administrator")
		}
		if err := removeTunnel(); err != nil {
			fmt.Fprintf(os.Stderr, "burrow-helper: %v\n", err)
		}
		if dir, err := dataDir(false); err == nil {
			os.RemoveAll(dir)
		}
		if os.Args[1] == "/uninstall" {
			uninstallDriver()
		}
	default:
		fatal("unknown command %q", os.Args[1])
	}
}

// openLog sends the helper's log to %ProgramData%\Burrow\log\helper.log
// (SYSTEM/Administrators only, created by the installer), restarted when it
// grows past 1 MiB.
func openLog() {
	pd, err := windows.KnownFolderPath(windows.FOLDERID_ProgramData, windows.KF_FLAG_DEFAULT)
	if err != nil {
		return
	}
	path := filepath.Join(pd, "Burrow", "log", "helper.log")
	flags := os.O_CREATE | os.O_WRONLY | os.O_APPEND
	if fi, err := os.Stat(path); err == nil && fi.Size() > 1<<20 {
		flags |= os.O_TRUNC
	}
	f, err := os.OpenFile(path, flags, 0o600)
	if err != nil {
		return
	}
	log.SetOutput(f)
	log.SetFlags(log.LstdFlags | log.LUTC)
	log.Printf("Burrow helper starting")
}
