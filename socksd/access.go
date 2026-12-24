package main

import (
	"errors"
	"net"
	"strings"
	"sync"
	"time"
)

// Access control for listeners that are reachable from other machines:
// an optional source allow-list, and a temporary lockout for sources that keep failing authentication.

var errAuthFailed = errors.New("auth failed")

const (
	banAfter    = 10               // failed logins from one address ...
	banWindow   = 60 * time.Second // ... within this window ...
	banDuration = 5 * time.Minute  // ... lock that address out for this long
	maxLockRecs = 4096
)

// parseAllow turns "1.2.3.4, 10.0.0.0/8" into networks. Loopback is always allowed.
func parseAllow(list string) ([]*net.IPNet, error) {
	var out []*net.IPNet
	for _, p := range strings.Split(list, ",") {
		p = strings.TrimSpace(p)
		if p == "" {
			continue
		}
		if !strings.Contains(p, "/") {
			if ip := net.ParseIP(p); ip != nil && ip.To4() != nil {
				p += "/32"
			} else {
				p += "/128"
			}
		}
		_, n, err := net.ParseCIDR(p)
		if err != nil {
			return nil, err
		}
		out = append(out, n)
	}
	return out, nil
}

func (s *server) sourceAllowed(c net.Conn) bool {
	if len(s.allow) == 0 {
		return true
	}
	ip := net.ParseIP(clientHost(c))
	if ip == nil {
		return false
	}
	if ip.IsLoopback() {
		return true
	}
	for _, n := range s.allow {
		if n.Contains(ip) {
			return true
		}
	}
	return false
}

type failRec struct {
	n      int
	first  time.Time
	banned time.Time
}

type lockout struct {
	mu sync.Mutex
	m  map[string]*failRec
}

func (l *lockout) isBanned(ip string) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	r := l.m[ip]
	return r != nil && time.Now().Before(r.banned)
}

func (l *lockout) fail(ip string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.m == nil {
		l.m = map[string]*failRec{}
	}
	now := time.Now()
	r := l.m[ip]
	if r == nil || now.Sub(r.first) > banWindow {
		r = &failRec{first: now}
		l.m[ip] = r
	}
	r.n++
	if r.n >= banAfter {
		r.banned = now.Add(banDuration)
	}
	if len(l.m) > maxLockRecs {
		for k, v := range l.m {
			if now.Sub(v.first) > banWindow && now.After(v.banned) {
				delete(l.m, k)
			}
		}
		// Hard cap even under a unique-IP spray within a single window.
		for k := range l.m {
			if len(l.m) <= maxLockRecs {
				break
			}
			if k != ip {
				delete(l.m, k)
			}
		}
	}
}
