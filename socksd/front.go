package main

import (
	"errors"
	"hash/fnv"
	"io"
	"math"
	"net"
	"sort"
	"sync"
	"sync/atomic"
	"time"
)

type memberCfg struct {
	Name      string `json:"name"`
	Sock      string `json:"sock"`
	Weight    int    `json:"weight"`
	Prio      int    `json:"prio"`
	State     string `json:"state"`      // healthy|degraded|down|recovering|draining|disabled
	LatencyMS int    `json:"latency_ms"` // latest probe RTT in ms (0 = unknown)
}

type frontCfg struct {
	Mode       string      `json:"mode"` // failover|latency|fastest|rr|lc|weighted|aggregate
	Sticky     bool        `json:"sticky"`
	Attempts   int         `json:"attempts"`
	DialMS     int         `json:"dial_ms"`
	TotalMS    int         `json:"total_ms"`
	KillOnDown bool        `json:"kill_on_down"`
	Members    []memberCfg `json:"members"`
}

type member struct {
	cfg      memberCfg
	sock     atomic.Value // string snapshot for race-free reads by dialVia
	active   atomic.Int64
	total    atomic.Int64
	fails    atomic.Int64
	rx, tx   atomic.Int64  // bytes relayed so far: rx = downloaded from the member, tx = uploaded to it
	rateUp   atomic.Uint64 // float64 bits: EWMA bytes/s (~3 s), client -> member
	rateDown atomic.Uint64 // float64 bits: EWMA bytes/s (~3 s), member -> client
	rttMS    atomic.Uint64 // float64 bits: live EWMA dial RTT in ms (0 = not measured yet)
	lastUp   int64         // counter values at the previous sample (sampler goroutine only)
	lastDown int64
	mu       sync.Mutex
	lastFail string
	lastTS   int64
	cur      int // smooth WRR state
	conns    map[net.Conn]struct{}
}

func (m *member) sockPath() string {
	if v := m.sock.Load(); v != nil {
		return v.(string)
	}
	return ""
}

func (m *member) noteFail(reason string) {
	m.fails.Add(1)
	m.mu.Lock()
	m.lastFail = reason
	m.lastTS = time.Now().Unix()
	m.mu.Unlock()
}

func (m *member) noteRTT(d time.Duration) {
	ms := float64(d.Microseconds()) / 1000.0
	if ms < 1.0 {
		ms = 1.0
	}
	prev := loadRate(&m.rttMS)
	if prev <= 0 {
		m.rttMS.Store(math.Float64bits(ms))
		return
	}
	// EWMA with alpha=0.35 responds quickly to latency spikes while smoothing single-packet noise.
	m.rttMS.Store(math.Float64bits(prev + 0.35*(ms-prev)))
}

func (m *member) effectiveRTT() float64 {
	if v := loadRate(&m.rttMS); v > 0 {
		return v
	}
	if m.cfg.LatencyMS > 0 {
		return float64(m.cfg.LatencyMS)
	}
	return 250.0 // unmeasured bridges rank behind measured low-ping bridges
}

func (m *member) recentFailPenalty(now int64) float64 {
	m.mu.Lock()
	ts := m.lastTS
	m.mu.Unlock()
	if ts > 0 && now-ts < 30 {
		return 150.0
	}
	return 0
}

func (m *member) track(c net.Conn) {
	m.mu.Lock()
	if m.conns == nil {
		m.conns = map[net.Conn]struct{}{}
	}
	m.conns[c] = struct{}{}
	m.mu.Unlock()
}

func (m *member) untrack(c net.Conn) {
	m.mu.Lock()
	delete(m.conns, c)
	m.mu.Unlock()
}

func (m *member) killAll() {
	m.mu.Lock()
	cs := make([]net.Conn, 0, len(m.conns))
	for c := range m.conns {
		cs = append(cs, c)
	}
	m.mu.Unlock()
	for _, c := range cs {
		c.Close()
	}
}

type balancer struct {
	mu      sync.Mutex
	cfg     frontCfg
	members []*member
	rr      uint64
}

func newBalancer() *balancer {
	b := &balancer{}
	b.setConfig(frontCfg{Mode: "failover"})
	go func() { // lock-free hot path: the relay only does atomic adds, this goroutine derives rates
		t := time.NewTicker(time.Second)
		last := time.Now()
		for now := range t.C {
			b.sample(now.Sub(last).Seconds())
			last = now
		}
	}()
	return b
}

func loadRate(v *atomic.Uint64) float64 { return math.Float64frombits(v.Load()) }

// sample updates every member's EWMA throughput (time constant ~3 s) from its byte counters.
func (b *balancer) sample(dt float64) {
	if dt <= 0 {
		return
	}
	alpha := 1 - math.Exp(-dt/3)
	b.mu.Lock()
	ms := append([]*member(nil), b.members...)
	b.mu.Unlock()
	for _, m := range ms {
		up, down := m.tx.Load(), m.rx.Load()
		iu, id := float64(up-m.lastUp)/dt, float64(down-m.lastDown)/dt
		m.lastUp, m.lastDown = up, down
		m.rateUp.Store(math.Float64bits(loadRate(&m.rateUp) + alpha*(iu-loadRate(&m.rateUp))))
		m.rateDown.Store(math.Float64bits(loadRate(&m.rateDown) + alpha*(id-loadRate(&m.rateDown))))
	}
}

// pickAggregate returns the index in el of the member with the lowest load ratio
// (EWMA up+down bytes/s divided by its weight = relative capacity). Ratios within 10% (or
// 32 KiB/s per capacity unit) count as tied, so a burst of new connections is not herded onto
// one member before the next sample; ties go to the fewest active connections per capacity
// unit, then round-robin. Caller holds b.mu.
func (b *balancer) pickAggregate(el []*member) int {
	ratio := make([]float64, len(el))
	best := math.MaxFloat64
	for i, m := range el {
		ratio[i] = (loadRate(&m.rateUp) + loadRate(&m.rateDown)) / float64(m.cfg.Weight)
		if ratio[i] < best {
			best = ratio[i]
		}
	}
	tol := math.Max(best*0.10, 32<<10)
	var tied []int
	bestAct := math.MaxFloat64
	for i, m := range el {
		if ratio[i] > best+tol {
			continue
		}
		act := float64(m.active.Load()) / float64(m.cfg.Weight)
		switch {
		case act < bestAct:
			bestAct, tied = act, []int{i}
		case act == bestAct:
			tied = append(tied, i)
		}
	}
	i := tied[int(b.rr%uint64(len(tied)))]
	b.rr++
	return i
}

// orderLatency sorts el in-place by lowest effective RTT (ms), preferring healthy
// over degraded members and breaking close ties (<= 10 ms) by fewest active connections/weight.
// Caller holds b.mu.
func (b *balancer) orderLatency(el []*member) {
	now := time.Now().Unix()
	score := func(m *member) float64 {
		s := m.effectiveRTT()
		if m.cfg.State == "degraded" {
			s += 250.0
		}
		s += m.recentFailPenalty(now)
		return s
	}
	sort.SliceStable(el, func(i, j int) bool {
		si, sj := score(el[i]), score(el[j])
		if math.Abs(si-sj) <= 10.0 {
			ai := float64(el[i].active.Load()) / float64(el[i].cfg.Weight)
			aj := float64(el[j].active.Load()) / float64(el[j].cfg.Weight)
			if ai != aj {
				return ai < aj
			}
		}
		return si < sj
	})
}

// orderFastest sorts el in-place by composite "best speed + lowest ping" score:
// combines live/probe RTT (ms) with congestion load (active sessions + live throughput
// normalized by member weight) so traffic always lands on the fastest, lowest-ping,
// uncongested bridge and automatically fails over to the next-best. Caller holds b.mu.
func (b *balancer) orderFastest(el []*member) {
	now := time.Now().Unix()
	score := func(m *member) float64 {
		w := float64(m.cfg.Weight)
		if w <= 0 {
			w = 1
		}
		rtt := m.effectiveRTT()
		actLoad := (float64(m.active.Load()) / w) * 40.0
		bwMBs := (loadRate(&m.rateUp) + loadRate(&m.rateDown)) / (1024.0 * 1024.0)
		bwLoad := (bwMBs / w) * 35.0
		s := rtt + actLoad + bwLoad + m.recentFailPenalty(now)
		if m.cfg.State == "degraded" {
			s += 200.0
		}
		return s
	}
	sort.SliceStable(el, func(i, j int) bool {
		return score(el[i]) < score(el[j])
	})
}

func (b *balancer) setConfig(c frontCfg) {
	if c.Mode == "" {
		c.Mode = "failover"
	}
	if c.Attempts <= 0 {
		c.Attempts = 3
	}
	if c.DialMS <= 0 {
		c.DialMS = 8000
	}
	if c.TotalMS <= 0 {
		c.TotalMS = 20000
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	old := map[string]*member{}
	for _, m := range b.members {
		old[m.cfg.Name] = m
	}
	var killed []*member
	nm := make([]*member, 0, len(c.Members))
	for _, mc := range c.Members {
		if mc.Weight <= 0 {
			mc.Weight = 1
		}
		if mc.State == "" {
			mc.State = "healthy"
		}
		m := old[mc.Name]
		if m == nil {
			m = &member{}
		} else if c.KillOnDown && isDownState(mc.State) && !isDownState(m.cfg.State) {
			killed = append(killed, m)
		}
		m.cfg = mc
		if mc.LatencyMS > 0 && loadRate(&m.rttMS) <= 0 {
			m.rttMS.Store(math.Float64bits(float64(mc.LatencyMS)))
		}
		m.sock.Store(mc.Sock)
		nm = append(nm, m)
		delete(old, mc.Name)
	}
	for _, m := range old { // removed members: drop their in-flight conns
		killed = append(killed, m)
	}
	sort.SliceStable(nm, func(i, j int) bool { return nm[i].cfg.Prio < nm[j].cfg.Prio })
	b.members, b.cfg = nm, c
	go func() {
		for _, m := range killed {
			m.killAll()
		}
	}()
}

func isDownState(s string) bool { return s == "down" || s == "disabled" }

func (b *balancer) setState(name, state string) bool {
	b.mu.Lock()
	var kill *member
	found := false
	for _, m := range b.members {
		if m.cfg.Name == name {
			found = true
			if b.cfg.KillOnDown && isDownState(state) && !isDownState(m.cfg.State) {
				kill = m
			}
			m.cfg.State = state
		}
	}
	b.mu.Unlock()
	if kill != nil {
		kill.killAll()
	}
	return found
}

// pick returns candidate members, best first. Eligible members come first,
// "recovering" ones are a last resort; down/draining/disabled are never used.
func (b *balancer) pick(client string) ([]*member, frontCfg) {
	b.mu.Lock()
	defer b.mu.Unlock()
	var el, last []*member
	for _, m := range b.members {
		switch m.cfg.State {
		case "healthy", "degraded":
			el = append(el, m)
		case "recovering":
			last = append(last, m)
		}
	}
	if len(el) > 1 {
		if b.cfg.Mode == "latency" {
			b.orderLatency(el)
			return append(el, last...), b.cfg
		}
		if b.cfg.Mode == "fastest" {
			b.orderFastest(el)
			return append(el, last...), b.cfg
		}
		var first int
		switch {
		case b.cfg.Mode == "failover":
			first = 0
		case b.cfg.Mode == "aggregate": // sticky is deliberately ignored: it would defeat load spreading
			first = b.pickAggregate(el)
		case b.cfg.Sticky:
			h := fnv.New32a()
			h.Write([]byte(client))
			first = int(h.Sum32() % uint32(len(el)))
		case b.cfg.Mode == "rr":
			first = int(b.rr % uint64(len(el)))
			b.rr++
		case b.cfg.Mode == "lc":
			best := int64(1 << 62)
			for i, m := range el {
				if a := m.active.Load(); a < best {
					best, first = a, i
				}
			}
		case b.cfg.Mode == "weighted":
			total, bi := 0, 0
			for i, m := range el {
				m.cur += m.cfg.Weight
				total += m.cfg.Weight
				if m.cur > el[bi].cur {
					bi = i
				}
			}
			el[bi].cur -= total
			first = bi
		}
		if first > 0 {
			rest := append([]*member{}, el[:first]...)
			el = append([]*member{el[first]}, append(rest, el[first+1:]...)...)
		}
	}
	return append(el, last...), b.cfg
}

// dialVia opens a SOCKS5 session to a member's internal unix socket, forwards
// the request and returns the connection plus the raw reply sent by the member.
func dialVia(m *member, req *request, attempt time.Duration) (net.Conn, []byte, byte, error) {
	d := net.Dialer{Timeout: 2 * time.Second}
	up, err := d.Dial("unix", m.sockPath())
	if err != nil {
		return nil, nil, repGeneral, err
	}
	up.SetDeadline(time.Now().Add(attempt))
	fail := func(e error) (net.Conn, []byte, byte, error) { up.Close(); return nil, nil, repGeneral, e }
	if _, err := up.Write(append([]byte{5, 1, 0}, req.raw...)); err != nil {
		return fail(err)
	}
	var mr [2]byte
	if _, err := io.ReadFull(up, mr[:]); err != nil || mr[0] != 5 || mr[1] != 0 {
		return fail(errors.New("member method negotiation failed"))
	}
	var h [4]byte
	if _, err := io.ReadFull(up, h[:]); err != nil {
		return fail(err)
	}
	raw := append([]byte{}, h[:]...)
	n := 4 + 2
	switch h[3] {
	case atypV4:
		n = 4 + 2
	case atypV6:
		n = 16 + 2
	default:
		return fail(errors.New("bad member reply"))
	}
	rest := make([]byte, n)
	if _, err := io.ReadFull(up, rest); err != nil {
		return fail(err)
	}
	raw = append(raw, rest...)
	up.SetDeadline(time.Time{})
	if h[1] != repOK {
		up.Close()
		return nil, raw, h[1], nil
	}
	return up, raw, repOK, nil
}

func (s *server) handleFront(c net.Conn, req *request) {
	if req.cmd != cmdConnect {
		sendReply(c, repCmdUnsupp, nil)
		return
	}
	cands, cfg := s.bal.pick(clientHost(c))
	if len(cands) == 0 {
		s.noteFail("no healthy member")
		sendReply(c, repGeneral, nil)
		return
	}
	deadline := time.Now().Add(time.Duration(cfg.TotalMS) * time.Millisecond)
	attempt := time.Duration(cfg.DialMS)*time.Millisecond + time.Second
	last := byte(repGeneral)
	for i, m := range cands {
		if i >= cfg.Attempts || time.Now().After(deadline) {
			break
		}
		t0 := time.Now()
		up, raw, rep, err := dialVia(m, req, attempt)
		if err != nil {
			m.noteFail(shortErr(err))
			continue
		}
		if rep != repOK {
			last = rep
			switch rep {
			case repRefused, repNotAllowed, repCmdUnsupp, repAtypUnsupp:
				c.Write(raw) // destination-side problem: not the member's fault
				return
			}
			m.noteFail("member reply " + repName(rep))
			continue
		}
		m.noteRTT(time.Since(t0))
		m.total.Add(1)
		m.active.Add(1)
		m.track(up)
		if _, err := c.Write(raw); err != nil {
			up.Close()
			m.untrack(up)
			m.active.Add(-1)
			return
		}
		tuneConn(c)
		relayCounted(c, up, s.idle, &m.tx, &m.rx)
		m.untrack(up)
		m.active.Add(-1)
		return
	}
	sendReply(c, last, nil)
}

func clientHost(c net.Conn) string {
	h, _, err := net.SplitHostPort(c.RemoteAddr().String())
	if err != nil {
		return c.RemoteAddr().String()
	}
	return h
}

func repName(r byte) string {
	return map[byte]string{1: "general failure", 3: "network unreachable", 4: "host unreachable", 5: "connection refused", 6: "ttl expired"}[r]
}
