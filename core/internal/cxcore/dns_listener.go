package cxcore

import (
	"context"
	"fmt"
	"sync/atomic"

	"github.com/metacubex/mihomo/adapter/inbound"
	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mihomo/config"
	mihomoDNS "github.com/metacubex/mihomo/dns"
	"github.com/miekg/dns"
	"github.com/sirupsen/logrus"
)

// Mihomo starts its DNS sockets asynchronously and does not report bind errors.
// Keep its protocol handlers, but own the sockets and the service handoff here.
type dnsListener struct {
	address string
	mark    int
	service atomic.Pointer[resolver.Service]
	tcp     dns.Server
	udp     dns.Server
}

func (l *dnsListener) ServeMsg(ctx context.Context, msg *dns.Msg) (*dns.Msg, error) {
	return (*l.service.Load()).ServeMsg(ctx, msg)
}

func (s *runtimeState) stopDNS() {
	if s.dns != nil {
		_ = s.dns.tcp.Shutdown()
		_ = s.dns.udp.Shutdown()
		s.dns = nil
	}
}

func (s *runtimeState) applyDNS(cfg *config.DNS) error {
	if cfg == nil || !cfg.Enable || cfg.Listen == "" {
		s.stopDNS()
		return nil
	}
	service := resolver.DefaultService
	if l := s.dns; l != nil && l.address == cfg.Listen && l.mark == cfg.ListenRoutingMark {
		l.service.Store(&service)
		return nil
	}
	s.stopDNS()
	lc := inbound.NewListenConfig()
	lc.SetRouteMark(cfg.ListenRoutingMark)
	tcp, err := lc.Listen(context.Background(), "tcp", cfg.Listen)
	if err != nil {
		return err
	}
	udp, err := lc.ListenPacket(context.Background(), "udp", cfg.Listen)
	if err != nil {
		_ = tcp.Close()
		return err
	}
	l := &dnsListener{address: cfg.Listen, mark: cfg.ListenRoutingMark}
	l.service.Store(&service)
	handler := &mihomoDNS.Server{}
	handler.SetService(l)
	l.tcp.Listener, l.tcp.Handler = tcp, handler.TCPHandler()
	l.udp.PacketConn, l.udp.Handler = udp, handler.UDPHandler()
	if err := activateDNS(&l.tcp); err != nil {
		_ = tcp.Close()
		_ = udp.Close()
		return err
	}
	if err := activateDNS(&l.udp); err != nil {
		_ = l.tcp.Shutdown()
		_ = udp.Close()
		return err
	}
	s.dns = l
	return nil
}

func activateDNS(server *dns.Server) error {
	// Shutdown before NotifyStartedFunc cannot close a not-yet-started server.
	ready := make(chan error)
	server.NotifyStartedFunc = func() { close(ready) }
	go func() {
		if err := server.ActivateAndServe(); err != nil {
			select {
			case <-ready:
				logrus.Errorf("DNS 监听意外停止: %v", err)
			default:
				ready <- fmt.Errorf("DNS 启动失败: %w", err)
			}
		}
	}()
	return <-ready
}
