package main

import (
	"crypto/subtle"
	"errors"
	"fmt"
	"io"
	"net"
	"strconv"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

var relayBufPool = sync.Pool{
	New: func() any {
		b := make([]byte, 64*1024)
		return &b
	},
}

const (
	repOK          = 0x00
	repGeneral     = 0x01
	repNotAllowed  = 0x02
	repNetUnreach  = 0x03
	repHostUnreach = 0x04
	repRefused     = 0x05
	repTTL         = 0x06
	repCmdUnsupp   = 0x07
	repAtypUnsupp  = 0x08

	cmdConnect = 0x01

	atypV4     = 0x01
	atypDomain = 0x03
	atypV6     = 0x04

	// halfCloseGrace bounds how long we wait for the reverse direction after
	// one side reaches EOF so dead VPN connections do not leak goroutines/FDs.
	halfCloseGrace = 15 * time.Second
)

type credentials struct{ user, pass string }

type request struct {
	cmd  byte
	atyp byte
	host string // domain or textual IP
	port uint16
	raw  []byte // full request bytes (VER..PORT), for forwarding
}

func (r *request) addr() string { return net.JoinHostPort(r.host, strconv.Itoa(int(r.port))) }

// negotiate performs the method selection (and RFC 1929 auth when creds != nil).
func negotiate(c net.Conn, creds *credentials) error {
	var h [2]byte
	if _, err := io.ReadFull(c, h[:]); err != nil {
		return err
	}
	if h[0] != 5 {
		return fmt.Errorf("bad version %d", h[0])
	}
	methods := make([]byte, h[1])
	if _, err := io.ReadFull(c, methods); err != nil {
		return err
	}
	want := byte(0x00)
	if creds != nil {
		want = 0x02
	}
	ok := false
	for _, m := range methods {
		if m == want {
			ok = true
		}
	}
	if !ok {
		c.Write([]byte{5, 0xff})
		return errors.New("no acceptable auth method")
	}
	if _, err := c.Write([]byte{5, want}); err != nil {
		return err
	}
	if creds == nil {
		return nil
	}
	var v [2]byte
	if _, err := io.ReadFull(c, v[:]); err != nil {
		return err
	}
	if v[0] != 1 {
		return errors.New("bad auth version")
	}
	u := make([]byte, v[1])
	if _, err := io.ReadFull(c, u); err != nil {
		return err
	}
	var pl [1]byte
	if _, err := io.ReadFull(c, pl[:]); err != nil {
		return err
	}
	p := make([]byte, pl[0])
	if _, err := io.ReadFull(c, p); err != nil {
		return err
	}
	uOK := subtle.ConstantTimeCompare(u, []byte(creds.user)) == 1
	pOK := subtle.ConstantTimeCompare(p, []byte(creds.pass)) == 1
	if !uOK || !pOK {
		c.Write([]byte{1, 1})
		return errAuthFailed
	}
	_, err := c.Write([]byte{1, 0})
	return err
}

func readRequest(c net.Conn) (*request, error) {
	var h [4]byte
	if _, err := io.ReadFull(c, h[:]); err != nil {
		return nil, err
	}
	if h[0] != 5 {
		return nil, fmt.Errorf("bad version %d", h[0])
	}
	r := &request{cmd: h[1], atyp: h[3], raw: append([]byte{}, h[:]...)}
	switch h[3] {
	case atypV4:
		var a [4]byte
		if _, err := io.ReadFull(c, a[:]); err != nil {
			return nil, err
		}
		r.raw = append(r.raw, a[:]...)
		r.host = net.IP(a[:]).String()
	case atypV6:
		var a [16]byte
		if _, err := io.ReadFull(c, a[:]); err != nil {
			return nil, err
		}
		r.raw = append(r.raw, a[:]...)
		r.host = net.IP(a[:]).String()
	case atypDomain:
		var l [1]byte
		if _, err := io.ReadFull(c, l[:]); err != nil {
			return nil, err
		}
		if l[0] == 0 {
			return nil, errors.New("empty domain")
		}
		d := make([]byte, l[0])
		if _, err := io.ReadFull(c, d); err != nil {
			return nil, err
		}
		r.raw = append(r.raw, l[0])
		r.raw = append(r.raw, d...)
		r.host = string(d)
	default:
		return r, errAtyp
	}
	var p [2]byte
	if _, err := io.ReadFull(c, p[:]); err != nil {
		return nil, err
	}
	r.raw = append(r.raw, p[:]...)
	r.port = uint16(p[0])<<8 | uint16(p[1])
	return r, nil
}

var errAtyp = errors.New("address type not supported")

func sendReply(c net.Conn, rep byte, bind net.Addr) error {
	b := []byte{5, rep, 0, atypV4, 0, 0, 0, 0, 0, 0}
	if ta, ok := bind.(*net.TCPAddr); ok && ta != nil {
		if ip4 := ta.IP.To4(); ip4 != nil {
			copy(b[4:8], ip4)
		} else if len(ta.IP) == 16 {
			b = append([]byte{5, rep, 0, atypV6}, ta.IP...)
			b = append(b, 0, 0)
		}
		n := len(b)
		b[n-2], b[n-1] = byte(ta.Port>>8), byte(ta.Port)
	}
	_, err := c.Write(b)
	return err
}

// repFromErr maps a dial error to a SOCKS reply code.
func repFromErr(err error) byte {
	switch {
	case errors.Is(err, syscall.ECONNREFUSED):
		return repRefused
	case errors.Is(err, syscall.ENETUNREACH):
		return repNetUnreach
	case errors.Is(err, syscall.EHOSTUNREACH):
		return repHostUnreach
	}
	var ne net.Error
	if errors.As(err, &ne) && ne.Timeout() {
		return repTTL
	}
	var de *net.DNSError
	if errors.As(err, &de) {
		return repHostUnreach
	}
	return repGeneral
}

func tuneConn(c net.Conn) {
	if tc, ok := c.(*net.TCPConn); ok {
		tc.SetNoDelay(true)
		tc.SetKeepAlive(true)
		tc.SetKeepAlivePeriod(30 * time.Second)
	}
}

func closeWrite(c net.Conn) {
	switch t := c.(type) {
	case *net.TCPConn:
		t.CloseWrite()
	case *net.UnixConn:
		t.CloseWrite()
	}
}

// relay copies both directions until both finish; returns bytes a->b, b->a.
// io.Copy between *net.TCPConn/*net.UnixConn uses splice(2) on Linux.
func relay(a, b net.Conn, idle time.Duration) (int64, int64) {
	return relayCounted(a, b, idle, nil, nil)
}

// relayCounted is relay that also adds the relayed bytes to up (a->b) and down (b->a) as they
// flow, with atomics only. Counters are updated in 256 KiB steps via io.CopyN, which keeps the
// splice(2) fast path (net.TCPConn.ReadFrom recognises io.LimitedReader).
// Once one direction closes, the remaining direction is given halfCloseGrace to finish so a
// stalled dead-tunnel peer cannot leak goroutines or file descriptors indefinitely.
func relayCounted(a, b net.Conn, idle time.Duration, up, down *atomic.Int64) (int64, int64) {
	type res struct {
		n   int64
		dir int
	}
	done := make(chan res, 2)
	pump := func(dst, src net.Conn, ctr *atomic.Int64, dir int) {
		var n int64
		switch {
		case idle > 0:
			n = idleCopy(dst, src, idle, ctr)
		case ctr != nil:
			n = countedCopy(dst, src, ctr)
		default:
			n, _ = io.Copy(dst, src)
		}
		closeWrite(dst)
		done <- res{n, dir}
	}
	go pump(b, a, up, 0)
	go pump(a, b, down, 1)
	var out [2]int64
	first := <-done
	out[first.dir] = first.n
	grace := halfCloseGrace
	if idle > 0 && idle < grace {
		grace = idle
	}
	// Bound the remaining half-open direction without breaking legitimate half-close responses.
	if first.dir == 0 {
		b.SetReadDeadline(time.Now().Add(grace))
	} else {
		a.SetReadDeadline(time.Now().Add(grace))
	}
	second := <-done
	out[second.dir] = second.n
	a.Close()
	b.Close()
	return out[0], out[1]
}

const countStep = 256 << 10

func countedCopy(dst, src net.Conn, ctr *atomic.Int64) int64 {
	var total int64
	for {
		n, err := io.CopyN(dst, src, countStep)
		ctr.Add(n)
		total += n
		if err != nil { // io.EOF or a real error: this direction is finished
			return total
		}
	}
}

func idleCopy(dst, src net.Conn, idle time.Duration, ctr *atomic.Int64) int64 {
	bp := relayBufPool.Get().(*[]byte)
	buf := *bp
	defer relayBufPool.Put(bp)

	refresh := idle / 4
	if refresh > 2*time.Second {
		refresh = 2 * time.Second
	}
	if refresh < 100*time.Millisecond {
		refresh = idle
	}
	now := time.Now()
	nextSet := now.Add(refresh)
	src.SetReadDeadline(now.Add(idle))

	var total int64
	for {
		n, err := src.Read(buf)
		if n > 0 {
			if _, werr := dst.Write(buf[:n]); werr != nil {
				return total
			}
			total += int64(n)
			if ctr != nil {
				ctr.Add(int64(n))
			}
			if cur := time.Now(); !cur.Before(nextSet) {
				src.SetReadDeadline(cur.Add(idle))
				nextSet = cur.Add(refresh)
			}
		}
		if err != nil {
			return total
		}
	}
}
