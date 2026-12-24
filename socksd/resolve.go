package main

import (
	"bufio"
	"context"
	"errors"
	"net"
	"os"
	"strings"
	"sync"
	"time"
)

// resolver resolves names itself with the nameservers from a resolv.conf-style file
// (the namespace's DNS), first over UDP and, if that fails, over TCP. It does not depend on
// /etc/resolv.conf or on the libc/Go system resolver configuration.
type resolver struct {
	path string
	mu   sync.Mutex
	at   time.Time
	srv  []string
}

func (r *resolver) servers() []string {
	r.mu.Lock()
	defer r.mu.Unlock()
	if time.Since(r.at) < 5*time.Second && r.srv != nil {
		return r.srv
	}
	var out []string
	if f, err := os.Open(r.path); err == nil {
		sc := bufio.NewScanner(f)
		for sc.Scan() {
			line := sc.Text()
			if i := strings.IndexAny(line, "#;"); i >= 0 {
				line = line[:i]
			}
			p := strings.Fields(line)
			if len(p) >= 2 && p[0] == "nameserver" {
				a := p[1]
				if _, _, err := net.SplitHostPort(a); err != nil {
					a = net.JoinHostPort(a, "53")
				}
				out = append(out, a)
			}
		}
		f.Close()
	}
	if len(out) == 0 {
		out = []string{"1.1.1.1:53", "8.8.8.8:53"}
	}
	r.srv, r.at = out, time.Now()
	return out
}

func (r *resolver) goResolver(network string, servers []string) *net.Resolver {
	var i int
	var mu sync.Mutex
	return &net.Resolver{PreferGo: true, Dial: func(ctx context.Context, _, _ string) (net.Conn, error) {
		mu.Lock()
		s := servers[i%len(servers)]
		i++
		mu.Unlock()
		var d net.Dialer
		return d.DialContext(ctx, network, s)
	}}
}

// lookup returns IPs for host: IPv4 first, then IPv6.
func (r *resolver) lookup(ctx context.Context, host string) ([]net.IP, error) {
	if ip := net.ParseIP(host); ip != nil {
		return []net.IP{ip}, nil
	}
	if host == "localhost" {
		return []net.IP{net.IPv4(127, 0, 0, 1), net.IPv6loopback}, nil
	}
	// Root multi-label FQDNs with a trailing dot so Go's PreferGo resolver does
	// not expand host /etc/resolv.conf search domains or ndots inside a netns.
	query := host
	if strings.Contains(query, ".") && !strings.HasSuffix(query, ".") {
		query += "."
	}
	srv := r.servers()
	var lastErr error
	for _, network := range []string{"udp", "tcp"} {
		cctx, cancel := context.WithTimeout(ctx, 3*time.Second)
		addrs, err := r.goResolver(network, srv).LookupIPAddr(cctx, query)
		cancel()
		if err == nil && len(addrs) > 0 {
			var v4, v6 []net.IP
			for _, a := range addrs {
				if a.IP.To4() != nil {
					v4 = append(v4, a.IP)
				} else {
					v6 = append(v6, a.IP)
				}
			}
			return append(v4, v6...), nil
		}
		if err != nil {
			lastErr = err
		}
		if ctx.Err() != nil {
			break
		}
	}
	if lastErr == nil {
		lastErr = errors.New("no addresses")
	}
	return nil, lastErr
}
