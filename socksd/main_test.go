package main

import (
	"encoding/binary"
	"io"
	"math"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"sync"
	"testing"
	"time"
)

func newMember(t *testing.T, name string) (*server, string) {
	t.Helper()
	dir, _ := os.MkdirTemp("/tmp", "sb")
	t.Cleanup(func() { os.RemoveAll(dir) })
	sock := filepath.Join(dir, name+".sock")
	ln, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	s := &server{role: "member", name: name, handshake: time.Second, dial: 500 * time.Millisecond, started: time.Now()}
	go s.serve(ln, false)
	t.Cleanup(func() { ln.Close() })
	return s, sock
}

func newFront(t *testing.T, cfg frontCfg) (*server, string) {
	t.Helper()
	s := &server{role: "front", handshake: time.Second, dial: time.Second, bal: newBalancer(), started: time.Now()}
	s.bal.setConfig(cfg)
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	go s.serve(ln, true)
	t.Cleanup(func() { ln.Close() })
	return s, ln.Addr().String()
}

func echoServer(t *testing.T, network, addr string) string {
	t.Helper()
	ln, err := net.Listen(network, addr)
	if err != nil {
		t.Skip("cannot listen on", addr)
	}
	t.Cleanup(func() { ln.Close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func() { io.Copy(c, c); c.Close() }()
		}
	}()
	return ln.Addr().String()
}

func socksConnect(proxy string, host string, port int, user, pass string) (net.Conn, byte, error) {
	c, err := net.DialTimeout("tcp", proxy, time.Second)
	if err != nil {
		return nil, 0, err
	}
	c.SetDeadline(time.Now().Add(5 * time.Second))
	if user != "" {
		c.Write([]byte{5, 1, 2})
	} else {
		c.Write([]byte{5, 1, 0})
	}
	var r [2]byte
	if _, err := io.ReadFull(c, r[:]); err != nil {
		return nil, 0, err
	}
	if user == "" && r[1] == 0xff {
		return c, 0xff, nil
	}
	if user != "" {
		if r[1] != 2 {
			return c, r[1], nil
		}
		c.Write(append(append([]byte{1, byte(len(user))}, user...), append([]byte{byte(len(pass))}, pass...)...))
		io.ReadFull(c, r[:])
		if r[1] != 0 {
			return c, 0xfe, nil
		}
	}
	req := []byte{5, 1, 0}
	if ip := net.ParseIP(host); ip != nil && ip.To4() != nil {
		req = append(req, 1)
		req = append(req, ip.To4()...)
	} else if ip != nil {
		req = append(req, 4)
		req = append(req, ip...)
	} else {
		req = append(req, 3, byte(len(host)))
		req = append(req, host...)
	}
	req = binary.BigEndian.AppendUint16(req, uint16(port))
	c.Write(req)
	var h [4]byte
	if _, err := io.ReadFull(c, h[:]); err != nil {
		return nil, 0, err
	}
	n := 6
	if h[3] == 4 {
		n = 18
	}
	io.ReadFull(c, make([]byte, n))
	return c, h[1], nil
}

func roundtrip(t *testing.T, c net.Conn) {
	t.Helper()
	c.Write([]byte("hello"))
	b := make([]byte, 5)
	if _, err := io.ReadFull(c, b); err != nil || string(b) != "hello" {
		t.Fatalf("echo failed: %v %q", err, b)
	}
}

func hostPort(a string) (string, int) {
	h, p, _ := net.SplitHostPort(a)
	n, _ := strconv.Atoi(p)
	return h, n
}

func memberDirect(t *testing.T) (*server, string) {
	s := &server{role: "member", handshake: time.Second, dial: 500 * time.Millisecond, started: time.Now()}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	go s.serve(ln, true)
	t.Cleanup(func() { ln.Close() })
	return s, ln.Addr().String()
}

func TestConnectV4Domain(t *testing.T) {
	_, px := memberDirect(t)
	e := echoServer(t, "tcp", "127.0.0.1:0")
	h, p := hostPort(e)
	for _, host := range []string{h, "localhost"} {
		c, rep, err := socksConnect(px, host, p, "", "")
		if err != nil || rep != 0 {
			t.Fatalf("%s: rep=%d err=%v", host, rep, err)
		}
		roundtrip(t, c)
		c.Close()
	}
}

func TestConnectV6(t *testing.T) {
	_, px := memberDirect(t)
	e := echoServer(t, "tcp", "[::1]:0")
	h, p := hostPort(e)
	c, rep, err := socksConnect(px, h, p, "", "")
	if err != nil || rep != 0 {
		t.Fatalf("rep=%d err=%v", rep, err)
	}
	roundtrip(t, c)
	c.Close()
}

func TestRefused(t *testing.T) {
	_, px := memberDirect(t)
	l, _ := net.Listen("tcp", "127.0.0.1:0")
	h, p := hostPort(l.Addr().String())
	l.Close()
	_, rep, _ := socksConnect(px, h, p, "", "")
	if rep != repRefused {
		t.Fatalf("want refused, got %d", rep)
	}
}

func TestAuth(t *testing.T) {
	s := &server{role: "member", creds: &credentials{"u", "p"}, handshake: time.Second, dial: time.Second, started: time.Now()}
	ln, _ := net.Listen("tcp", "127.0.0.1:0")
	go s.serve(ln, true)
	defer ln.Close()
	e := echoServer(t, "tcp", "127.0.0.1:0")
	h, p := hostPort(e)
	c, rep, err := socksConnect(ln.Addr().String(), h, p, "u", "p")
	if err != nil || rep != 0 {
		t.Fatalf("good auth failed: %d %v", rep, err)
	}
	roundtrip(t, c)
	c.Close()
	if _, rep, _ := socksConnect(ln.Addr().String(), h, p, "u", "bad"); rep != 0xfe {
		t.Fatalf("bad password accepted: %d", rep)
	}
	if _, rep, _ := socksConnect(ln.Addr().String(), h, p, "", ""); rep != 0xff {
		t.Fatalf("no-auth client accepted: %d", rep)
	}
}

func TestMalformedAndSlowloris(t *testing.T) {
	_, px := memberDirect(t)
	c, _ := net.Dial("tcp", px)
	c.Write([]byte{4, 1, 0})
	c.SetReadDeadline(time.Now().Add(2 * time.Second))
	if _, err := c.Read(make([]byte, 1)); err == nil {
		t.Fatal("garbage should be closed")
	}
	c.Close()
	c2, _ := net.Dial("tcp", px)
	c2.SetReadDeadline(time.Now().Add(3 * time.Second))
	start := time.Now()
	if _, err := c2.Read(make([]byte, 1)); err == nil || time.Since(start) > 2500*time.Millisecond {
		t.Fatalf("slowloris not dropped in time: %v", time.Since(start))
	}
	c2.Close()
	c3, _ := net.Dial("tcp", px)
	c3.Write([]byte{5, 1, 0, 5, 2, 0, 1, 127, 0, 0, 1, 0, 80})
	b := make([]byte, 12)
	io.ReadFull(c3, b[:2])
	io.ReadFull(c3, b[:10])
	c3.Close()
	if b[1] != repCmdUnsupp {
		t.Fatalf("want cmd unsupported, got %d", b[1])
	}
}

func TestFrontFailoverRetryAndKill(t *testing.T) {
	_, sa := newMember(t, "a")
	_, sb := newMember(t, "b")
	e := echoServer(t, "tcp", "127.0.0.1:0")
	h, p := hostPort(e)
	fs, px := newFront(t, frontCfg{Mode: "failover", KillOnDown: true, Members: []memberCfg{
		{Name: "a", Sock: sa, Prio: 0}, {Name: "b", Sock: sb, Prio: 1}}})
	c, rep, _ := socksConnect(px, h, p, "", "")
	if rep != 0 {
		t.Fatal(rep)
	}
	roundtrip(t, c)
	c.Close()
	if fs.bal.members[0].total.Load() != 1 {
		t.Fatal("expected member a to serve")
	}
	os.Remove(sa)
	c2, rep, _ := socksConnect(px, h, p, "", "")
	if rep != 0 {
		t.Fatalf("retry failed: %d", rep)
	}
	roundtrip(t, c2)
	if fs.bal.members[1].total.Load() != 1 || fs.bal.members[0].fails.Load() == 0 {
		t.Fatal("expected b to serve after a failed")
	}
	fs.bal.setState("b", "down")
	c2.SetReadDeadline(time.Now().Add(2 * time.Second))
	c2.Write([]byte("x"))
	if _, err := c2.Read(make([]byte, 1)); err == nil {
		t.Fatal("in-flight conn on down member should be closed")
	}
	c2.Close()
	if _, rep, _ := socksConnect(px, h, p, "", ""); rep != repGeneral {
		t.Fatalf("want general failure, got %d", rep)
	}
}

func TestFrontConcurrentSetConfigNoRace(t *testing.T) {
	_, sa := newMember(t, "a")
	e := echoServer(t, "tcp", "127.0.0.1:0")
	h, p := hostPort(e)
	fs, px := newFront(t, frontCfg{Mode: "failover", Members: []memberCfg{{Name: "a", Sock: sa}}})
	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		for i := 0; i < 40; i++ {
			fs.bal.setConfig(frontCfg{Mode: "failover", Members: []memberCfg{{Name: "a", Sock: sa, Weight: 1 + (i % 3)}}})
		}
	}()
	go func() {
		defer wg.Done()
		for i := 0; i < 20; i++ {
			c, rep, err := socksConnect(px, h, p, "", "")
			if err == nil && rep == 0 {
				roundtrip(t, c)
				c.Close()
			}
		}
	}()
	wg.Wait()
}

func distribution(t *testing.T, cfg frontCfg, n int, clients []string) map[string]int {
	t.Helper()
	e := echoServer(t, "tcp", "127.0.0.1:0")
	h, p := hostPort(e)
	var ms []memberCfg
	for i, nm := range []string{"a", "b", "c"} {
		_, sock := newMember(t, nm)
		w := 1
		if cfg.Mode == "weighted" {
			w = []int{1, 2, 3}[i]
		}
		ms = append(ms, memberCfg{Name: nm, Sock: sock, Prio: i, Weight: w})
	}
	cfg.Members = ms
	fs, px := newFront(t, cfg)
	for i := 0; i < n; i++ {
		c, rep, err := socksConnect(px, h, p, "", "")
		if err != nil || rep != 0 {
			t.Fatalf("conn %d: %d %v", i, rep, err)
		}
		c.Close()
	}
	out := map[string]int{}
	for _, m := range fs.bal.members {
		out[m.cfg.Name] = int(m.total.Load())
	}
	return out
}

func TestRoundRobinAndWeighted(t *testing.T) {
	d := distribution(t, frontCfg{Mode: "rr"}, 300, nil)
	for k, v := range d {
		if v != 100 {
			t.Fatalf("rr %s=%d (%v)", k, v, d)
		}
	}
	d = distribution(t, frontCfg{Mode: "weighted"}, 600, nil)
	if d["a"] != 100 || d["b"] != 200 || d["c"] != 300 {
		t.Fatalf("weighted %v", d)
	}
}

func TestLeastConn(t *testing.T) {
	e := echoServer(t, "tcp", "127.0.0.1:0")
	h, p := hostPort(e)
	_, sa := newMember(t, "a")
	_, sb := newMember(t, "b")
	fs, px := newFront(t, frontCfg{Mode: "lc", Members: []memberCfg{{Name: "a", Sock: sa}, {Name: "b", Sock: sb}}})
	var keep []net.Conn
	defer func() {
		for _, c := range keep {
			c.Close()
		}
	}()
	for i := 0; i < 10; i++ {
		c, rep, _ := socksConnect(px, h, p, "", "")
		if rep != 0 {
			t.Fatal(rep)
		}
		roundtrip(t, c)
		keep = append(keep, c)
	}
	a, b := fs.bal.members[0].active.Load(), fs.bal.members[1].active.Load()
	if a != 5 || b != 5 {
		t.Fatalf("lc imbalance %d/%d", a, b)
	}
}

func TestStickyPick(t *testing.T) {
	b := newBalancer()
	b.setConfig(frontCfg{Mode: "rr", Sticky: true, Members: []memberCfg{{Name: "a"}, {Name: "b"}, {Name: "c"}}})
	for _, ip := range []string{"10.0.0.1", "10.0.0.2", "10.0.0.3", "192.168.1.9"} {
		first, _ := b.pick(ip)
		for i := 0; i < 20; i++ {
			again, _ := b.pick(ip)
			if again[0] != first[0] {
				t.Fatalf("sticky broke for %s", ip)
			}
		}
	}
}

func TestDrainingAndRecoveringOrder(t *testing.T) {
	b := newBalancer()
	b.setConfig(frontCfg{Mode: "failover", Members: []memberCfg{
		{Name: "a", Prio: 0, State: "draining"}, {Name: "b", Prio: 1, State: "recovering"}, {Name: "c", Prio: 2, State: "healthy"}}})
	c, _ := b.pick("x")
	if len(c) != 2 || c[0].cfg.Name != "c" || c[1].cfg.Name != "b" {
		t.Fatalf("bad candidate order: %v", c)
	}
}

func TestProbeTLSDetectsBlackhole(t *testing.T) {
	ln, _ := net.Listen("tcp", "127.0.0.1:0")
	defer ln.Close()
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			defer c.Close()
		}
	}()
	r := probeTarget(ln.Addr().String(), 700*time.Millisecond, true)
	if r["ok"] != false || r["tcp"] != true {
		t.Fatalf("want tcp ok but probe failed, got %v", r)
	}
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {}))
	defer srv.Close()
	r = probeTarget(srv.Listener.Addr().String(), 2*time.Second, true)
	if r["ok"] != true {
		t.Fatalf("TLS server should pass: %v", r)
	}
	if r := probeTarget(ln.Addr().String(), time.Second, false); r["ok"] != true {
		t.Fatalf("plain tcp probe: %v", r)
	}
}

func fakeDNS(t *testing.T, udp, tcp bool) string {
	t.Helper()
	answer := func(q []byte) []byte {
		i := 12
		for q[i] != 0 {
			i += int(q[i]) + 1
		}
		qn := q[12 : i+5]
		r := append([]byte{}, q[:2]...)
		r = append(r, 0x81, 0x80)
		r = append(r, q[4:6]...)
		r = append(r, 0, 1, 0, 0, 0, 0)
		r = append(r, qn...)
		if q[i+2] == 1 { // A
			r = append(r, 0xc0, 0x0c, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 127, 0, 0, 1)
		} else {
			r[7] = 0
		}
		return r
	}
	var port string
	if udp {
		pc, err := net.ListenPacket("udp", "127.0.0.1:0")
		if err != nil {
			t.Skip("no udp")
		}
		t.Cleanup(func() { pc.Close() })
		port = pc.LocalAddr().String()
		go func() {
			b := make([]byte, 512)
			for {
				n, a, err := pc.ReadFrom(b)
				if err != nil {
					return
				}
				pc.WriteTo(answer(append([]byte{}, b[:n]...)), a)
			}
		}()
	}
	if tcp {
		addr := "127.0.0.1:0"
		if port != "" {
			addr = port
		}
		ln, err := net.Listen("tcp", addr)
		if err != nil {
			t.Skip("no tcp")
		}
		t.Cleanup(func() { ln.Close() })
		port = ln.Addr().String()
		go func() {
			for {
				c, err := ln.Accept()
				if err != nil {
					return
				}
				go func() {
					defer c.Close()
					var l [2]byte
					for {
						if _, err := io.ReadFull(c, l[:]); err != nil {
							return
						}
						q := make([]byte, int(l[0])<<8|int(l[1]))
						if _, err := io.ReadFull(c, q); err != nil {
							return
						}
						a := answer(q)
						c.Write(append([]byte{byte(len(a) >> 8), byte(len(a))}, a...))
					}
				}()
			}
		}()
	}
	return port
}

func TestProbeTargetUsesNamespaceDNS(t *testing.T) {
	ns := fakeDNS(t, true, false)
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {}))
	defer srv.Close()
	_, p := hostPort(srv.Listener.Addr().String())
	dir, _ := os.MkdirTemp("/tmp", "sbdnsprobe")
	t.Cleanup(func() { os.RemoveAll(dir) })
	rc := filepath.Join(dir, "resolv.conf")
	os.WriteFile(rc, []byte("nameserver "+ns+"\n"), 0o644)
	s := &server{res: &resolver{path: rc}}
	r := s.probeTarget(net.JoinHostPort("probe.invalid.example", strconv.Itoa(p)), 2*time.Second, true)
	if r["ok"] != true {
		t.Fatalf("probeTarget should resolve via namespace DNS: %v", r)
	}
}

func memberWithDNS(t *testing.T, ns string) string {
	dir, _ := os.MkdirTemp("/tmp", "sbdns")
	t.Cleanup(func() { os.RemoveAll(dir) })
	rc := filepath.Join(dir, "resolv.conf")
	os.WriteFile(rc, []byte("nameserver "+ns+"\n"), 0o600)
	s := &server{role: "member", handshake: time.Second, dial: 4 * time.Second, started: time.Now(), res: &resolver{path: rc}}
	ln, _ := net.Listen("tcp", "127.0.0.1:0")
	go s.serve(ln, true)
	t.Cleanup(func() { ln.Close() })
	return ln.Addr().String()
}

func TestDomainResolvesViaNamespaceDNS(t *testing.T) {
	e := echoServer(t, "tcp", "127.0.0.1:0")
	_, p := hostPort(e)
	for name, cfg := range map[string][2]bool{"udp": {true, false}, "tcp-only": {false, true}} {
		ns := fakeDNS(t, cfg[0], cfg[1])
		px := memberWithDNS(t, ns)
		c, rep, err := socksConnect(px, "anything.example", p, "", "")
		if err != nil || rep != 0 {
			t.Fatalf("%s: rep=%d err=%v", name, rep, err)
		}
		roundtrip(t, c)
		c.Close()
	}
}

func TestDomainFailureIsHostUnreachable(t *testing.T) {
	px := memberWithDNS(t, "127.0.0.1:1")
	_, rep, _ := socksConnect(px, "nope.example", 80, "", "")
	if rep != repHostUnreach {
		t.Fatalf("want host unreachable, got %d", rep)
	}
}

func setRate(m *member, up, down float64) {
	m.rateUp.Store(math.Float64bits(up))
	m.rateDown.Store(math.Float64bits(down))
}

func aggBalancer(weights ...int) *balancer {
	b := newBalancer()
	var ms []memberCfg
	for i, w := range weights {
		ms = append(ms, memberCfg{Name: string(rune('a' + i)), Sock: "/nonexistent", Prio: i, Weight: w})
	}
	b.setConfig(frontCfg{Mode: "aggregate", Sticky: true, Members: ms})
	return b
}

func TestAggregateWeightsProportionalToCapacity(t *testing.T) {
	b := aggBalancer(1, 2, 3)
	got := map[string]int{}
	for i := 0; i < 600; i++ {
		c, _ := b.pick("10.0.0.1")
		c[0].active.Add(1)
		got[c[0].cfg.Name]++
	}
	for name, want := range map[string]int{"a": 100, "b": 200, "c": 300} {
		if d := got[name] - want; d < -12 || d > 12 {
			t.Fatalf("%s got %d want ~%d (%v)", name, got[name], want, got)
		}
	}
}

func TestAggregateAvoidsHighMeasuredRate(t *testing.T) {
	b := aggBalancer(1, 1, 1)
	setRate(b.members[0], 40<<20, 10<<20)
	for i := 0; i < 30; i++ {
		c, _ := b.pick("x")
		if c[0].cfg.Name == "a" {
			t.Fatalf("pick %d chose the busiest member", i)
		}
		c[0].active.Add(1)
	}
	b2 := aggBalancer(1, 3)
	setRate(b2.members[0], 5<<20, 5<<20)
	setRate(b2.members[1], 12<<20, 12<<20)
	if c, _ := b2.pick("x"); c[0].cfg.Name != "b" {
		t.Fatalf("capacity-normalised load: want b, got %s", c[0].cfg.Name)
	}
}

func TestAggregateExcludesDownDrainingAndKeepsRecoveringLast(t *testing.T) {
	b := aggBalancer(1, 1, 1, 1)
	b.setState("a", "down")
	b.setState("b", "draining")
	b.setState("c", "recovering")
	for i := 0; i < 10; i++ {
		c, _ := b.pick("x")
		if len(c) != 2 || c[0].cfg.Name != "d" || c[1].cfg.Name != "c" {
			t.Fatalf("want [d c], got %v", names(c))
		}
	}
	b.setState("d", "disabled")
	if c, _ := b.pick("x"); len(c) != 1 || c[0].cfg.Name != "c" {
		t.Fatalf("only the recovering member should remain: %v", names(c))
	}
}

func names(ms []*member) []string {
	var o []string
	for _, m := range ms {
		o = append(o, m.cfg.Name)
	}
	return o
}

func TestAggregateRetryOnDeadMemberStillWorks(t *testing.T) {
	_, sa := newMember(t, "a")
	_, sb := newMember(t, "b")
	e := echoServer(t, "tcp", "127.0.0.1:0")
	h, p := hostPort(e)
	fs, px := newFront(t, frontCfg{Mode: "aggregate", Members: []memberCfg{{Name: "a", Sock: sa, Prio: 0}, {Name: "b", Sock: sb, Prio: 1}}})
	os.Remove(sa)
	for i := 0; i < 5; i++ {
		c, rep, _ := socksConnect(px, h, p, "", "")
		if rep != 0 {
			t.Fatalf("conn %d: rep %d", i, rep)
		}
		roundtrip(t, c)
		c.Close()
	}
	if fs.bal.members[1].total.Load() != 5 || fs.bal.members[0].fails.Load() == 0 {
		t.Fatalf("expected all 5 on b after a failed (a fails=%d)", fs.bal.members[0].fails.Load())
	}
}

func TestLiveByteCountersAndRateSampling(t *testing.T) {
	_, sa := newMember(t, "a")
	e := echoServer(t, "tcp", "127.0.0.1:0")
	h, p := hostPort(e)
	fs, px := newFront(t, frontCfg{Mode: "aggregate", Members: []memberCfg{{Name: "a", Sock: sa}}})
	c, rep, _ := socksConnect(px, h, p, "", "")
	if rep != 0 {
		t.Fatal(rep)
	}
	defer c.Close()
	payload := make([]byte, 2<<20)
	go func() { c.Write(payload) }()
	if _, err := io.ReadFull(c, make([]byte, len(payload))); err != nil {
		t.Fatal(err)
	}
	m := fs.bal.members[0]
	if m.tx.Load() < 1<<20 || m.rx.Load() < 1<<20 {
		t.Fatalf("live counters too low: tx=%d rx=%d", m.tx.Load(), m.rx.Load())
	}
	fs.bal.sample(1)
	if loadRate(&m.rateUp) <= 0 || loadRate(&m.rateDown) <= 0 {
		t.Fatal("EWMA rates should be positive after a sample")
	}
	st := fs.stats()
	if st["rate_up"].(int64) <= 0 || st["rate_down"].(int64) <= 0 {
		t.Fatalf("stats must expose group totals: %v", st["rate_up"])
	}
	ms := st["members"].([]map[string]interface{})
	if ms[0]["rate_down"].(int64) <= 0 {
		t.Fatal("stats must expose per-member rates")
	}
}

type addrConn struct {
	net.Conn
	ra net.Addr
}

func (a addrConn) RemoteAddr() net.Addr { return a.ra }

func TestAllowListSources(t *testing.T) {
	allow, err := parseAllow("203.0.113.7, 10.0.0.0/8, 2001:db8::/32")
	if err != nil || len(allow) != 3 {
		t.Fatalf("parse: %v %v", allow, err)
	}
	s := &server{allow: allow}
	at := func(ip string) bool {
		return s.sourceAllowed(addrConn{ra: &net.TCPAddr{IP: net.ParseIP(ip), Port: 1}})
	}
	for ip, want := range map[string]bool{"203.0.113.7": true, "203.0.113.8": false, "10.9.8.7": true, "11.0.0.1": false,
		"2001:db8::5": true, "2001:dead::1": false, "127.0.0.1": true, "::1": true} {
		if at(ip) != want {
			t.Fatalf("%s: want %v", ip, want)
		}
	}
	if !(&server{}).sourceAllowed(addrConn{ra: &net.TCPAddr{IP: net.ParseIP("8.8.8.8")}}) {
		t.Fatal("empty allow-list must allow everyone")
	}
	if _, err := parseAllow("not-an-ip"); err == nil {
		t.Fatal("bad entry must be rejected")
	}
}

func TestAllowListDropsOtherSourcesAtAccept(t *testing.T) {
	allow, _ := parseAllow("10.0.0.0/8")
	s := &server{role: "member", handshake: time.Second, dial: time.Second, allow: allow, started: time.Now()}
	ln, _ := net.Listen("tcp", "127.0.0.1:0")
	go s.serve(ln, true)
	defer ln.Close()
	e := echoServer(t, "tcp", "127.0.0.1:0")
	h, p := hostPort(e)
	c, rep, err := socksConnect(ln.Addr().String(), h, p, "", "")
	if err != nil || rep != 0 {
		t.Fatalf("loopback must always work: %d %v", rep, err)
	}
	c.Close()
}

func TestLockoutAfterRepeatedAuthFailures(t *testing.T) {
	var l lockout
	for i := 0; i < banAfter-1; i++ {
		l.fail("198.51.100.9")
	}
	if l.isBanned("198.51.100.9") {
		t.Fatal("not yet")
	}
	l.fail("198.51.100.9")
	if !l.isBanned("198.51.100.9") || l.isBanned("198.51.100.10") {
		t.Fatal("only the failing source must be locked out")
	}
}

func TestBadPasswordsLockOutTheSourceOverTheWire(t *testing.T) {
	s := &server{role: "member", creds: &credentials{"u", "correct-horse-battery"}, handshake: time.Second, dial: time.Second, started: time.Now()}
	ln, _ := net.Listen("tcp", "127.0.0.1:0")
	go s.serve(ln, true)
	defer ln.Close()
	e := echoServer(t, "tcp", "127.0.0.1:0")
	h, p := hostPort(e)
	var wg sync.WaitGroup
	for i := 0; i < banAfter+2; i++ {
		wg.Add(1)
		go func() { defer wg.Done(); socksConnect(ln.Addr().String(), h, p, "u", "wrong") }()
	}
	wg.Wait()
	if c, rep, err := socksConnect(ln.Addr().String(), h, p, "u", "correct-horse-battery"); err == nil && rep == 0 {
		c.Close()
		t.Fatal("locked-out source must be refused")
	}
}

func TestLatencyAndFastestModes(t *testing.T) {
	b := newBalancer()
	b.setConfig(frontCfg{
		Mode: "latency",
		Members: []memberCfg{
			{Name: "slow", Sock: "/tmp/s1.sock", Weight: 1, Prio: 10, State: "healthy", LatencyMS: 220},
			{Name: "fast", Sock: "/tmp/s2.sock", Weight: 1, Prio: 20, State: "healthy", LatencyMS: 45},
			{Name: "mid", Sock: "/tmp/s3.sock", Weight: 1, Prio: 15, State: "healthy", LatencyMS: 110},
		},
	})
	cands, _ := b.pick("127.0.0.1")
	if len(cands) != 3 || cands[0].cfg.Name != "fast" || cands[1].cfg.Name != "mid" || cands[2].cfg.Name != "slow" {
		t.Fatalf("latency order wrong: %v, %v, %v", cands[0].cfg.Name, cands[1].cfg.Name, cands[2].cfg.Name)
	}
	// Fastest mode combines latency + active load + bandwidth load.
	b.setConfig(frontCfg{
		Mode: "fastest",
		Members: []memberCfg{
			{Name: "lowping_busy", Sock: "/tmp/s1.sock", Weight: 1, Prio: 10, State: "healthy", LatencyMS: 50},
			{Name: "fast_free", Sock: "/tmp/s2.sock", Weight: 2, Prio: 10, State: "healthy", LatencyMS: 65},
		},
	})
	// Saturate lowping_busy with active sessions & throughput so fast_free wins composite score.
	b.members[0].active.Store(8)
	b.members[0].rateDown.Store(math.Float64bits(6 * 1024 * 1024))
	cands2, _ := b.pick("127.0.0.1")
	if len(cands2) != 2 || cands2[0].cfg.Name != "fast_free" {
		t.Fatalf("fastest mode should prefer uncongested fast_free, got %s", cands2[0].cfg.Name)
	}
	// Live RTT update via noteRTT updates effectiveRTT.
	b.members[1].noteRTT(30 * time.Millisecond)
	if got := b.members[1].effectiveRTT(); got >= 65 {
		t.Fatalf("expected live EWMA RTT to decrease below 65ms, got %.1f", got)
	}
}
