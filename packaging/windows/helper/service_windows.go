package main

import (
	"errors"
	"fmt"
	"log"
	"net"
	"sync"
	"time"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/svc"
	"golang.zx2c4.com/wireguard/ipc/namedpipe"
)

const pipePath = `\\.\pipe\burrow-helper`

// Pipe ACL:
//   - SYSTEM and Administrators: full control.
//   - INTERACTIVE (S-1-5-4: users logged on at the console or over Remote
//     Desktop, i.e. whoever can run the app): read + write data only. No
//     FILE_CREATE_PIPE_INSTANCE, so nobody else can add server instances,
//     and Listen creates the first instance with FILE_FLAG_FIRST_PIPE_INSTANCE
//     so the name cannot be squatted before the service starts.
//
// Network logons, services and other non-interactive tokens get nothing.
// Restricting it to the installing user instead would break every other
// account on the PC (and the installer often runs as a different admin).
// What a caller can do is limited anyway: bring up a tunnel from a strictly
// validated config (no scripts, one peer), take down a tunnel it owns, and
// read counters. A tunnel owned by another user can only be replaced or
// stopped by an elevated administrator.
// Interactive users: read/write data + attributes + EA, never FILE_APPEND_DATA
// (create pipe instance), same as OpenVPN's interactive service pipe.
const pipeSDDL = "O:SYG:SYD:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;0x0012019b;;;IU)"

type helperService struct {
	mu        sync.Mutex
	owner     string // SID string of the user who brought the tunnel up
	lastError string // why the last tunnel stopped (until the next up)
}

func (h *helperService) Execute(args []string, r <-chan svc.ChangeRequest, changes chan<- svc.Status) (bool, uint32) {
	changes <- svc.Status{State: svc.StartPending}

	// A tunnel left over from before a reboot / crash: nobody owns it now.
	// One still running (the helper restarted under it) gets its DNS
	// protection back; if that fails, take it down rather than leak.
	if st := queryTunnel(); !st.running {
		removeTunnel()
	} else if err := restoreDNSProtection(); err != nil {
		log.Printf("could not restore DNS protection, stopping the tunnel: %v", err)
		removeTunnel()
	}

	sd, err := windows.SecurityDescriptorFromString(pipeSDDL)
	if err != nil {
		log.Printf("pipe security descriptor: %v", err)
		return true, 1
	}
	l, err := (&namedpipe.ListenConfig{SecurityDescriptor: sd, InputBufferSize: 16384, OutputBufferSize: 4096}).Listen(pipePath)
	if err != nil {
		log.Printf("listen %s: %v", pipePath, err)
		return true, 2
	}
	go h.serve(l)

	changes <- svc.Status{State: svc.Running, Accepts: svc.AcceptStop | svc.AcceptShutdown}
	for c := range r {
		switch c.Cmd {
		case svc.Interrogate:
			changes <- c.CurrentStatus
		case svc.Stop, svc.Shutdown:
			changes <- svc.Status{State: svc.StopPending}
			l.Close()
			// The tunnel service runs on its own; uninstall / upgrade remove it
			// with /cleanup. On shutdown Windows stops it anyway.
			return false, 0
		}
	}
	return false, 0
}

func (h *helperService) serve(l net.Listener) {
	for {
		conn, err := l.Accept()
		if err != nil {
			if errors.Is(err, net.ErrClosed) {
				return
			}
			time.Sleep(100 * time.Millisecond)
			continue
		}
		go h.handle(conn)
	}
}

type caller struct {
	sid   string
	admin bool
}

// identify returns the pipe client's user SID and whether its token is
// elevated, by briefly impersonating it.
func identify(conn net.Conn) (caller, error) {
	hc, ok := conn.(interface{ Handle() windows.Handle })
	if !ok {
		return caller{}, errors.New("no pipe handle")
	}
	// Identify the client by its process token. (ImpersonateNamedPipeClient
	// only works after data has been read from the pipe, and fails with
	// ERROR_CANNOT_IMPERSONATE before that.)
	var pid uint32
	if err := windows.GetNamedPipeClientProcessId(hc.Handle(), &pid); err != nil {
		return caller{}, fmt.Errorf("client process id: %w", err)
	}
	proc, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, pid)
	if err != nil {
		return caller{}, fmt.Errorf("open client process %d: %w", pid, err)
	}
	defer windows.CloseHandle(proc)
	var tok windows.Token
	if err := windows.OpenProcessToken(proc, windows.TOKEN_QUERY, &tok); err != nil {
		return caller{}, fmt.Errorf("client token: %w", err)
	}
	defer tok.Close()
	user, err := tok.GetTokenUser()
	if err != nil {
		return caller{}, err
	}
	return caller{sid: user.User.Sid.String(), admin: tok.IsElevated()}, nil
}

func (h *helperService) handle(conn net.Conn) {
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(60 * time.Second))
	who, err := identify(conn)
	var rep reply
	if err != nil {
		rep = failure(codePermission, "cannot identify the caller")
	} else if req, err := readRequest(conn); err != nil {
		rep = failure(codeUnknown, err.Error())
	} else {
		rep = h.dispatch(req, who)
		if !rep.OK {
			log.Printf("request %q from %s (admin=%v) failed: %s %s", req.Command, who.sid, who.admin, rep.Code, rep.Error)
		}
	}
	if err != nil || (!rep.OK && rep.Code == codeUnknown) {
		log.Printf("request rejected: %s %s (identify: %v)", rep.Code, rep.Error, err)
	}
	conn.Write(rep.encode())
}

func (h *helperService) dispatch(req *request, who caller) reply {
	h.mu.Lock()
	defer h.mu.Unlock()
	switch req.Command {
	case "status":
		return h.status(who)
	case "up":
		st := queryTunnel()
		if st.running && h.owner != "" && h.owner != who.sid && !who.admin {
			return failure(codePermission, "WireGuard is in use by another user on this computer.")
		}
		c, err := parseConfig(req.Body)
		if err != nil {
			return failure(codeConfigInvalid, err.Error())
		}
		fullTunnel := c.hasDefaultRoute()
		switch req.Args["killswitch"] {
		case "on":
			c.applyKillSwitch(true)
		case "off", "":
			c.applyKillSwitch(false)
		default:
			return failure(codeConfigInvalid, "bad killswitch value")
		}
		h.owner, h.lastError = "", ""
		code, err := startTunnel(c)
		if err != nil {
			log.Printf("tunnel start failed: %v", err)
			return failure(code, err.Error())
		}
		// With the kill switch on, wireguard-windows already restricts DNS to
		// the tunnel's servers. Without it nothing does, and Windows also asks
		// the network's own DNS server: block that (fail closed).
		// Split-tunnel profiles (no /0 route) keep using the network's DNS
		// for everything else, so nothing is blocked for them.
		if req.Args["killswitch"] != "on" && fullTunnel && len(c.DNS) > 0 {
			if err := protectDNS(c.DNS); err != nil {
				log.Printf("DNS protection failed: %v", err)
				removeTunnel()
				return failure(codeUnknown, "Could not protect DNS lookups: "+err.Error())
			}
		}
		h.owner = who.sid
		log.Printf("tunnel up for %s (kill switch %s)", who.sid, req.Args["killswitch"])
		return reply{OK: true, Running: true, Mine: true, State: "running"}
	case "down":
		st := queryTunnel()
		if st.state != "absent" && h.owner != "" && h.owner != who.sid && !who.admin {
			return failure(codePermission, "The WireGuard tunnel belongs to another user.")
		}
		if err := removeTunnel(); err != nil {
			return failure(codeUnknown, err.Error())
		}
		h.owner = ""
		log.Printf("tunnel down (by %s)", who.sid)
		return reply{OK: true}
	default:
		return failure(codeUnknown, "unknown command")
	}
}

func (h *helperService) status(who caller) reply {
	st := queryTunnel()
	if st.err != nil && !st.running {
		h.lastError = st.err.Error()
	}
	rep := reply{
		OK:      true,
		Running: st.running,
		// Unknown owner (helper restarted while the tunnel ran): the app that
		// re-attaches may manage it.
		Mine:  st.running && (h.owner == "" || h.owner == who.sid),
		State: st.state,
		Rx:    st.rx,
		Tx:    st.tx,
		Error: h.lastError,
	}
	if !st.handshake.IsZero() {
		rep.Handshake = st.handshake.UnixMilli()
	}
	if !st.running && st.state == "stopped" {
		// Crashed / failed tunnel: clean up so the next status is "absent".
		removeTunnel()
	}
	return rep
}
