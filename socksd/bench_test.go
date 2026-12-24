package main

import (
	"bytes"
	"io"
	"net"
	"testing"
	"time"
)

func BenchmarkSocksdRelayIdleTimeout(b *testing.B) {
	// Target echo/sink server that sends 4 MiB per connection
	const payloadSize = 4 << 20
	payload := bytes.Repeat([]byte("S"), 64*1024)
	tgt, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		b.Fatal(err)
	}
	defer tgt.Close()
	go func() {
		for {
			c, err := tgt.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				rem := payloadSize
				for rem > 0 {
					n := len(payload)
					if n > rem {
						n = rem
					}
					if _, err := c.Write(payload[:n]); err != nil {
						return
					}
					rem -= n
				}
			}(c)
		}
	}()

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		b.Fatal(err)
	}
	defer ln.Close()

	srv := &server{
		role:      "member",
		name:      "bench",
		handshake: 5 * time.Second,
		dial:      5 * time.Second,
		idle:      300 * time.Second,
		started:   time.Now(),
	}
	go srv.serve(ln, false)

	ta := tgt.Addr().(*net.TCPAddr)
	req := []byte{5, 1, 0, atypV4, 127, 0, 0, 1, byte(ta.Port >> 8), byte(ta.Port)}

	b.SetBytes(payloadSize)
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		c, err := net.Dial("tcp", ln.Addr().String())
		if err != nil {
			b.Fatal(err)
		}
		if _, err := c.Write([]byte{5, 1, 0}); err != nil {
			b.Fatal(err)
		}
		var m [2]byte
		if _, err := io.ReadFull(c, m[:]); err != nil || m[1] != 0 {
			b.Fatalf("method: %v %v", m, err)
		}
		if _, err := c.Write(req); err != nil {
			b.Fatal(err)
		}
		var rep [10]byte
		if _, err := io.ReadFull(c, rep[:]); err != nil || rep[1] != 0 {
			b.Fatalf("reply: %v %v", rep, err)
		}
		n, err := io.Copy(io.Discard, c)
		c.Close()
		if err != nil || n != payloadSize {
			b.Fatalf("got %d err=%v", n, err)
		}
	}
}
