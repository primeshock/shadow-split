// shadow-split-socksd: lightweight stdlib-only SOCKS5 daemon for Shadow Split's
// integrated WireGuard/OpenVPN bridge.
//
//	member: dials from the VPN network namespace it runs in (NetworkNamespacePath)
//	front : load-balances / fails over across member unix sockets (host namespace)
//
// Listeners are inherited via systemd socket activation (LISTEN_FDS); with no
// activation it falls back to --listen/--internal (used by tests & direct exec).
package main

import (
	"bufio"
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

const version = "1.2.0"

type server struct {
	role      string
	name      string
	creds     *credentials
	handshake time.Duration
	dial      time.Duration
	idle      time.Duration
	bal       *balancer
	res       *resolver
	allow     []*net.IPNet // sources allowed on TCP listeners (empty = any); loopback is always allowed
	lock      lockout

	active, total    atomic.Int64
	dialFail, dialTO atomic.Int64
	rx, tx           atomic.Int64
	mu               sync.Mutex
	lastFail         string
	lastTS           int64
	started          time.Time
}

func (s *server) noteFail(reason string) {
	s.mu.Lock()
	s.lastFail, s.lastTS = reason, time.Now().Unix()
	s.mu.Unlock()
}

func shortErr(err error) string {
	s := err.Error()
	if i := strings.LastIndex(s, ": "); i >= 0 {
		s = s[i+2:]
	}
	return s
}

func (s *server) serve(ln net.Listener, public bool) {
	for {
		c, err := ln.Accept()
		if err != nil {
			if errors.Is(err, net.ErrClosed) {
				return
			}
			time.Sleep(20 * time.Millisecond) // EMFILE etc.
			continue
		}
		if public {
			if !s.sourceAllowed(c) || s.lock.isBanned(clientHost(c)) {
				c.Close()
				continue
			}
		}
		go s.handle(c, public)
	}
}

func (s *server) handle(c net.Conn, public bool) {
	defer c.Close()
	tuneConn(c)
	c.SetDeadline(time.Now().Add(s.handshake))
	var creds *credentials
	if public {
		creds = s.creds
	}
	if err := negotiate(c, creds); err != nil {
		if public && errors.Is(err, errAuthFailed) {
			s.lock.fail(clientHost(c))
			time.Sleep(300 * time.Millisecond) // slow down password guessing
		}
		return
	}
	req, err := readRequest(c)
	if err != nil {
		if errors.Is(err, errAtyp) {
			sendReply(c, repAtypUnsupp, nil)
		}
		return
	}
	c.SetDeadline(time.Time{})
	s.active.Add(1)
	s.total.Add(1)
	defer s.active.Add(-1)
	if s.role == "front" {
		s.handleFront(c, req)
		return
	}
	s.handleMember(c, req)
}

func (s *server) getResolver() *resolver {
	if s != nil && s.res != nil {
		return s.res
	}
	return &resolver{path: "/etc/resolv.conf"}
}

// dialTarget resolves the host with the namespace's own DNS and dials the resulting addresses in turn.
func (s *server) dialTarget(req *request) (net.Conn, error) {
	ctx, cancel := context.WithTimeout(context.Background(), s.dial)
	defer cancel()
	ips, err := s.getResolver().lookup(ctx, req.host)
	if err != nil {
		return nil, &net.DNSError{Err: shortErr(err), Name: req.host, IsNotFound: true}
	}
	d := net.Dialer{KeepAlive: 30 * time.Second}
	var last error
	deadline, _ := ctx.Deadline()
	maxTry := len(ips)
	if maxTry > 4 {
		maxTry = 4
	}
	for i := 0; i < maxTry; i++ {
		ip := ips[i]
		left := time.Until(deadline)
		if left <= 0 {
			if last == nil {
				last = context.DeadlineExceeded
			}
			break
		}
		remain := maxTry - i
		per := left
		if remain > 1 {
			per = left/time.Duration(remain) + 500*time.Millisecond
			if per > left {
				per = left
			}
		}
		cctx, c2 := context.WithTimeout(ctx, per)
		c, err := d.DialContext(cctx, "tcp", net.JoinHostPort(ip.String(), strconv.Itoa(int(req.port))))
		c2()
		if err == nil {
			return c, nil
		}
		last = err
	}
	return nil, last
}

func (s *server) handleMember(c net.Conn, req *request) {
	if req.cmd != cmdConnect {
		sendReply(c, repCmdUnsupp, nil)
		return
	}
	up, err := s.dialTarget(req)
	if err != nil {
		rep := repFromErr(err)
		if rep != repRefused {
			s.dialFail.Add(1)
			if rep == repTTL {
				s.dialTO.Add(1)
			}
			s.noteFail(shortErr(err))
		}
		sendReply(c, rep, nil)
		return
	}
	tuneConn(up)
	if sendReply(c, repOK, up.LocalAddr()) != nil {
		up.Close()
		return
	}
	a, b := relay(c, up, s.idle)
	s.tx.Add(a)
	s.rx.Add(b)
}

// ---- control socket (JSON lines)

type ctlReq struct {
	Cmd       string    `json:"cmd"`
	Member    string    `json:"member"`
	State     string    `json:"state"`
	Targets   []string  `json:"targets"`
	TimeoutMS int       `json:"timeout_ms"`
	Config    *frontCfg `json:"config"`
}

func (s *server) stats() map[string]interface{} {
	s.mu.Lock()
	lf, lt := s.lastFail, s.lastTS
	s.mu.Unlock()
	st := map[string]interface{}{
		"role": s.role, "name": s.name, "version": version, "uptime": int(time.Since(s.started).Seconds()),
		"active": s.active.Load(), "total": s.total.Load(), "dial_fail": s.dialFail.Load(),
		"dial_timeout": s.dialTO.Load(), "rx": s.rx.Load(), "tx": s.tx.Load(),
		"last_fail": lf, "last_fail_ts": lt,
	}
	if s.role == "front" {
		s.bal.mu.Lock()
		ms := []map[string]interface{}{}
		for _, m := range s.bal.members {
			m.mu.Lock()
			lf, lt := m.lastFail, m.lastTS
			m.mu.Unlock()
			ms = append(ms, map[string]interface{}{
				"name": m.cfg.Name, "state": m.cfg.State, "weight": m.cfg.Weight, "prio": m.cfg.Prio,
				"active": m.active.Load(), "total": m.total.Load(), "fails": m.fails.Load(),
				"rx": m.rx.Load(), "tx": m.tx.Load(), "last_fail": lf, "last_fail_ts": lt,
				"rate_up": int64(loadRate(&m.rateUp)), "rate_down": int64(loadRate(&m.rateDown)),
				"rtt_ms": int64(m.effectiveRTT() + 0.5),
			})
		}
		st["mode"], st["sticky"] = s.bal.cfg.Mode, s.bal.cfg.Sticky
		var ru, rd float64
		for _, m := range s.bal.members {
			ru += loadRate(&m.rateUp)
			rd += loadRate(&m.rateDown)
		}
		st["rate_up"], st["rate_down"] = int64(ru), int64(rd)
		s.bal.mu.Unlock()
		st["members"] = ms
	}
	return st
}

func probeSNI(host string) string {
	if net.ParseIP(host) == nil {
		return host
	}
	switch host {
	case "1.1.1.1", "1.0.0.1":
		return "one.one.one.one"
	case "8.8.8.8", "8.8.4.4":
		return "dns.google"
	default:
		return ""
	}
}

// probeTarget dials t from this namespace using the namespace's own DNS resolver.
// For port 443 (or forceTLS) it also completes a TLS handshake with its own bounded
// handshake budget so a slow TCP connect does not falsely look like an MTU black hole.
func (s *server) probeTarget(t string, to time.Duration, forceTLS bool) map[string]interface{} {
	t0 := time.Now()
	host, port, err := net.SplitHostPort(t)
	if err != nil {
		return map[string]interface{}{"target": t, "tcp": false, "ok": false, "err": shortErr(err), "ms": int64(0)}
	}
	ctx, cancel := context.WithTimeout(context.Background(), to)
	defer cancel()
	ips, err := s.getResolver().lookup(ctx, host)
	if err != nil {
		return map[string]interface{}{"target": t, "tcp": false, "ok": false, "err": "dns: " + shortErr(err), "ms": time.Since(t0).Milliseconds()}
	}
	var c net.Conn
	var dialErr error
	d := net.Dialer{}
	for i, ip := range ips {
		if i >= 2 {
			break
		}
		c, dialErr = d.DialContext(ctx, "tcp", net.JoinHostPort(ip.String(), port))
		if dialErr == nil {
			break
		}
	}
	r := map[string]interface{}{"target": t, "tcp": dialErr == nil}
	if dialErr != nil {
		r["ok"], r["err"] = false, shortErr(dialErr)
		r["ms"] = time.Since(t0).Milliseconds()
		return r
	}
	defer c.Close()
	if forceTLS || port == "443" {
		// Give TLS its own budget (min of to or 4s, never starved by slow TCP connect).
		tlsBudget := to
		if tlsBudget > 4*time.Second {
			tlsBudget = 4 * time.Second
		}
		c.SetDeadline(time.Now().Add(tlsBudget))
		tc := tls.Client(c, &tls.Config{InsecureSkipVerify: true, ServerName: probeSNI(host), MinVersion: tls.VersionTLS12})
		if err := tc.Handshake(); err != nil {
			r["ok"], r["err"] = false, "tcp ok but TLS handshake failed: "+shortErr(err)
			r["ms"] = time.Since(t0).Milliseconds()
			return r
		}
	}
	r["ok"] = true
	r["ms"] = time.Since(t0).Milliseconds()
	return r
}

func probeTarget(t string, to time.Duration, forceTLS bool) map[string]interface{} {
	return (&server{}).probeTarget(t, to, forceTLS)
}

func (s *server) probe(targets []string, to time.Duration) []map[string]interface{} {
	res := make([]map[string]interface{}, len(targets))
	var wg sync.WaitGroup
	for i, t := range targets {
		wg.Add(1)
		go func(i int, t string) {
			defer wg.Done()
			res[i] = s.probeTarget(t, to, false)
		}(i, t)
	}
	wg.Wait()
	return res
}

func (s *server) ctlConn(c net.Conn) {
	defer c.Close()
	dec := json.NewDecoder(bufio.NewReader(io.LimitReader(c, 1<<20)))
	enc := json.NewEncoder(c)
	for {
		var r ctlReq
		if err := dec.Decode(&r); err != nil {
			return
		}
		var out interface{}
		switch r.Cmd {
		case "stats":
			out = s.stats()
		case "ping":
			out = map[string]bool{"ok": true}
		case "probe":
			to := time.Duration(r.TimeoutMS) * time.Millisecond
			if to <= 0 {
				to = 3 * time.Second
			}
			out = map[string]interface{}{"results": s.probe(r.Targets, to)}
		case "config", "set-config":
			if s.role != "front" || r.Config == nil {
				out = map[string]interface{}{"ok": false, "err": "not a front daemon"}
				break
			}
			s.bal.setConfig(*r.Config)
			out = map[string]bool{"ok": true}
		case "state":
			if s.role != "front" {
				out = map[string]interface{}{"ok": false, "err": "not a front daemon"}
				break
			}
			out = map[string]bool{"ok": s.bal.setState(r.Member, r.State)}
		default:
			out = map[string]interface{}{"ok": false, "err": "unknown cmd"}
		}
		if enc.Encode(out) != nil {
			return
		}
	}
}

// ---- listeners

func inheritedListeners() []net.Listener {
	if os.Getenv("LISTEN_PID") != fmt.Sprint(os.Getpid()) {
		return nil
	}
	n := 0
	fmt.Sscan(os.Getenv("LISTEN_FDS"), &n)
	var out []net.Listener
	for fd := 3; fd < 3+n; fd++ {
		syscall.CloseOnExec(fd)
		f := os.NewFile(uintptr(fd), "listener")
		ln, err := net.FileListener(f)
		f.Close()
		if err != nil {
			log.Fatalf("inherited fd %d: %v", fd, err)
		}
		out = append(out, ln)
	}
	os.Unsetenv("LISTEN_PID")
	os.Unsetenv("LISTEN_FDS")
	return out
}

func isLoopback(a net.Addr) bool {
	ta, ok := a.(*net.TCPAddr)
	return ok && ta.IP.IsLoopback()
}

func loadCreds(path string) *credentials {
	if path == "" {
		return nil
	}
	b, err := os.ReadFile(path)
	if err != nil {
		log.Fatalf("auth file: %v", err)
	}
	line := strings.TrimRight(string(b), "\r\n")
	i := strings.Index(line, ":")
	if i < 1 {
		log.Fatalf("auth file must contain user:pass")
	}
	return &credentials{line[:i], line[i+1:]}
}

func main() {
	role := flag.String("role", "member", "member|front")
	name := flag.String("name", "", "instance name")
	listen := flag.String("listen", "", "public TCP listen addr (when not socket-activated)")
	internal := flag.String("internal", "", "internal unix socket path (when not socket-activated)")
	ctl := flag.String("ctl", "", "control unix socket path")
	authFile := flag.String("auth-file", "", "file with user:pass for public listeners")
	cfgFile := flag.String("config", "", "front: JSON config file")
	allowList := flag.String("allow", "", "comma-separated IPs/CIDRs allowed to use TCP listeners (loopback always allowed)")
	resolv := flag.String("resolv", "/etc/resolv.conf", "resolv.conf-style file with the DNS servers to use")
	hs := flag.Duration("handshake-timeout", 5*time.Second, "SOCKS negotiation timeout")
	dt := flag.Duration("dial-timeout", 8*time.Second, "outbound dial timeout")
	idle := flag.Duration("idle-timeout", 0, "idle timeout (0=off; non-zero disables splice)")
	ver := flag.Bool("version", false, "print version")
	flag.Parse()
	if *ver {
		fmt.Println(version)
		return
	}
	log.SetFlags(0)
	s := &server{role: *role, name: *name, creds: loadCreds(*authFile), handshake: *hs, dial: *dt, idle: *idle, started: time.Now(), res: &resolver{path: *resolv}}
	if a, err := parseAllow(*allowList); err != nil {
		log.Fatalf("--allow: %v", err)
	} else {
		s.allow = a
	}
	if *role == "front" {
		s.bal = newBalancer()
		if *cfgFile != "" {
			b, err := os.ReadFile(*cfgFile)
			if err == nil {
				var c frontCfg
				if json.Unmarshal(b, &c) == nil {
					s.bal.setConfig(c)
				} else {
					log.Printf("config file unreadable, starting empty")
				}
			}
		}
	} else if *role != "member" {
		log.Fatal("role must be member or front")
	}

	type lst struct {
		ln     net.Listener
		public bool
	}
	var lsts []lst
	for _, ln := range inheritedListeners() {
		lsts = append(lsts, lst{ln, ln.Addr().Network() != "unix"})
	}
	if len(lsts) == 0 {
		if *listen != "" {
			ln, err := net.Listen("tcp", *listen)
			if err != nil {
				log.Fatal(err)
			}
			lsts = append(lsts, lst{ln, true})
		}
		if *internal != "" {
			os.Remove(*internal)
			ln, err := net.Listen("unix", *internal)
			if err != nil {
				log.Fatal(err)
			}
			os.Chmod(*internal, 0o600)
			lsts = append(lsts, lst{ln, false})
		}
	}
	if len(lsts) == 0 {
		log.Fatal("no listeners (no socket activation, --listen or --internal)")
	}
	for _, l := range lsts {
		if l.public && !isLoopback(l.ln.Addr()) && s.creds == nil {
			log.Fatalf("refusing open proxy on non-loopback %s: configure authentication", l.ln.Addr())
		}
	}
	var ctlLn net.Listener
	if *ctl != "" {
		os.Remove(*ctl)
		cl, err := net.Listen("unix", *ctl)
		if err != nil {
			log.Fatal(err)
		}
		ctlLn = cl
		os.Chmod(*ctl, 0o600)
		go func() {
			for {
				c, err := cl.Accept()
				if err != nil {
					return
				}
				go s.ctlConn(c)
			}
		}()
	}
	for _, l := range lsts {
		go s.serve(l.ln, l.public)
	}
	sig := make(chan os.Signal, 1)
	signal.Notify(sig, syscall.SIGTERM, syscall.SIGINT)
	<-sig
	for _, l := range lsts {
		l.ln.Close()
	}
	if ctlLn != nil {
		ctlLn.Close()
	}
	// Give active relays a brief drain window before exit.
	drainDeadline := time.Now().Add(2 * time.Second)
	for s.active.Load() > 0 && time.Now().Before(drainDeadline) {
		time.Sleep(50 * time.Millisecond)
	}
	if *ctl != "" {
		os.Remove(*ctl)
	}
}
