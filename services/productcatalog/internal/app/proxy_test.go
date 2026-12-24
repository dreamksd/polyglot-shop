package app_test

import (
	"io"
	"net"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// dbProxy는 서비스와 실제 PostgreSQL 사이의 TCP 중계기다.
// 연결을 끊거나 다시 이어 DB 장애와 회복을 재현한다.
type dbProxy struct {
	addr   string
	target string
	frozen atomic.Bool // 켜면 연결은 유지한 채 응답만 멈춘다.

	mu       sync.Mutex
	listener net.Listener
	conns    map[net.Conn]struct{}
}

func newDBProxy(t *testing.T, target string) *dbProxy {
	t.Helper()
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	p := &dbProxy{addr: l.Addr().String(), target: target, conns: map[net.Conn]struct{}{}}
	p.serve(l)
	t.Cleanup(p.stop)
	return p
}

func (p *dbProxy) serve(l net.Listener) {
	p.mu.Lock()
	p.listener = l
	p.mu.Unlock()
	go func() {
		for {
			client, err := l.Accept()
			if err != nil {
				return
			}
			server, err := net.Dial("tcp", p.target)
			if err != nil {
				client.Close()
				continue
			}
			p.mu.Lock()
			if p.listener != l {
				p.mu.Unlock()
				client.Close()
				server.Close()
				return
			}
			p.conns[client] = struct{}{}
			p.conns[server] = struct{}{}
			p.mu.Unlock()
			go p.pipe(client, server)
			go p.pipe(server, client)
		}
	}()
}

func (p *dbProxy) pipe(dst, src net.Conn) {
	_, _ = io.Copy(freezer{dst, &p.frozen}, src)
	dst.Close()
	src.Close()
	p.mu.Lock()
	delete(p.conns, dst)
	delete(p.conns, src)
	p.mu.Unlock()
}

// stop은 새 연결을 거부하고 기존 연결을 모두 끊는다.
func (p *dbProxy) stop() {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.listener != nil {
		p.listener.Close()
		p.listener = nil
	}
	for c := range p.conns {
		c.Close()
	}
}

func (p *dbProxy) start(t *testing.T) {
	t.Helper()
	l, err := net.Listen("tcp", p.addr)
	if err != nil {
		t.Fatal(err)
	}
	p.serve(l)
}

type freezer struct {
	net.Conn
	frozen *atomic.Bool
}

func (f freezer) Write(b []byte) (int, error) {
	for f.frozen.Load() {
		time.Sleep(10 * time.Millisecond)
	}
	return f.Conn.Write(b)
}
