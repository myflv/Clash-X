package cxcore

import (
	"context"
	"errors"
	"fmt"
	"net"
	"strconv"
	"strings"

	"github.com/metacubex/mihomo/adapter/inbound"
	"github.com/metacubex/mihomo/config"
	"github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/listener"
	custom "github.com/metacubex/mihomo/listener/inbound"
)

// PatchInboundListeners only logs Listen errors. Capture them synchronously
// without rebinding unchanged listeners or probing ports owned by other apps.
type checkedInbound struct {
	constant.InboundListener
	err error
}

func (l *checkedInbound) Listen(tunnel constant.Tunnel) error {
	l.err = l.InboundListener.Listen(tunnel)
	if l.err != nil {
		// These multi-socket listeners retain partial binds on failure. Other
		// types may have no underlying server until Listen succeeds.
		switch l.InboundListener.(type) {
		case *custom.Mixed, *custom.HTTP, *custom.Socks, *custom.Redir, *custom.TProxy, *custom.Tunnel:
			_ = l.Close()
		}
	}
	return l.err
}

func (s *runtimeState) applyConfig(cfg *config.Config) error {
	applying := *cfg
	if cfg.DNS != nil {
		dns := *cfg.DNS
		dns.Listen = ""
		applying.DNS = &dns
	}
	applying.Listeners = make(map[string]constant.InboundListener, len(cfg.Listeners))
	for name, l := range cfg.Listeners {
		applying.Listeners[name] = &checkedInbound{InboundListener: l}
	}
	// Release an obsolete DNS listener before executor.ApplyConfig so a proxy
	// or custom listener can reuse that port during a live reload.
	if s.dns != nil && (cfg.DNS == nil || !cfg.DNS.Enable || cfg.DNS.Listen != s.dns.address || cfg.DNS.ListenRoutingMark != s.dns.mark) {
		s.stopDNS()
	}
	executor.ApplyConfig(&applying, true)
	for _, l := range applying.Listeners {
		if l.(*checkedInbound).err != nil {
			return fmt.Errorf("%w: 自定义监听器启动失败", errListener)
		}
	}
	if err := s.applyDNS(cfg.DNS); err != nil {
		return fmt.Errorf("%w: DNS 无法监听: %v", errListener, err)
	}
	return nil
}

func inboundAddress(g *config.General, port int) string {
	host := "127.0.0.1"
	if g.AllowLan && g.BindAddress != "localhost" {
		host = strings.Trim(g.BindAddress, "[]")
		if host == "*" {
			host = ""
		}
	}
	return net.JoinHostPort(host, strconv.Itoa(port))
}

type requiredPort struct {
	name string
	port int
	udp  bool
}

func requiredPorts(g *config.General) []requiredPort {
	return []requiredPort{
		{"混合代理", g.MixedPort, true}, {"HTTP", g.Port, false},
		{"SOCKS", g.SocksPort, true}, {"Redir", g.RedirPort, false},
		{"TProxy", g.TProxyPort, true},
	}
}

// Check both protocols before handing sockets to Mihomo. Its mixed listener
// can retain a closed TCP handle if UDP binding fails partway through apply.
func probePort(address string, udp bool) error {
	lc := inbound.NewListenConfig()
	if udp {
		packet, err := lc.ListenPacket(context.Background(), "udp", address)
		if err != nil {
			return fmt.Errorf("UDP: %w", err)
		}
		defer packet.Close()
	}
	tcp, err := lc.Listen(context.Background(), "tcp", address)
	if err != nil {
		return fmt.Errorf("TCP: %w", err)
	}
	return tcp.Close()
}

func preflightListeners(previous, next *config.Config) error {
	g := next.General
	occupied := make(map[int]bool)
	if previous != nil {
		for _, in := range requiredPorts(previous.General) {
			occupied[in.port] = true
		}
		if dns := previous.DNS; dns != nil && dns.Enable && dns.Listen != "" {
			if _, p, err := net.SplitHostPort(dns.Listen); err == nil {
				if port, err := strconv.Atoi(p); err == nil {
					occupied[port] = true
				}
			}
		}
	}
	seen := make(map[int]bool)
	for _, in := range requiredPorts(g) {
		if in.port == 0 {
			continue
		}
		if in.port < 0 || in.port > 65535 || seen[in.port] {
			return fmt.Errorf("%s 端口 %d 无效或重复", in.name, in.port)
		}
		seen[in.port] = true
		if !occupied[in.port] {
			if err := probePort(inboundAddress(g, in.port), in.udp); err != nil {
				return fmt.Errorf("%s 端口 %d 无法监听: %w", in.name, in.port, err)
			}
		}
	}
	if dns := next.DNS; dns != nil && dns.Enable && dns.Listen != "" {
		_, p, err := net.SplitHostPort(dns.Listen)
		port, portErr := strconv.Atoi(p)
		if err != nil || portErr != nil || port < 1 || port > 65535 || seen[port] {
			return errors.New("DNS 端口无效或与代理端口冲突")
		}
		if previous != nil && previous.DNS.Enable && previous.DNS.Listen == dns.Listen {
			return nil
		}
		if err := probePort(dns.Listen, true); err != nil {
			return fmt.Errorf("DNS 无法监听: %w", err)
		}
	}
	return nil
}

func checkListeners(cfg *config.Config, requireTun bool) error {
	g := cfg.General
	if requireTun && g.Tun.Enable != listener.GetTunConf().Enable {
		return errors.New("TUN 状态未生效，请检查虚拟网卡及权限")
	}
	ports := listener.GetPorts()
	actual := [...]int{ports.MixedPort, ports.Port, ports.SocksPort, ports.RedirPort, ports.TProxyPort}
	for i, in := range requiredPorts(g) {
		if actual[i] != in.port {
			return fmt.Errorf("%s 端口 %d 未就绪", in.name, in.port)
		}
	}
	if g.TuicServer.Enable != listener.GetTuicConf().Enable || (g.ShadowSocksConfig != "") != (ports.ShadowSocksConfig != "") || (g.VmessConfig != "") != (ports.VmessConfig != "") {
		return errors.New("附加代理监听器未就绪")
	}
	for _, in := range requiredPorts(g) {
		if in.udp && in.port != 0 {
			if err := listenerReady(g, in); err != nil {
				return err
			}
		}
	}
	return nil
}

// GetPorts keeps returning Address after a failed UDP bind. A real accepted
// probe would race with Mihomo's unsynchronized inbound filters on reload.
func listenerReady(g *config.General, in requiredPort) error {
	probe, err := inbound.NewListenConfig().Listen(context.Background(), "tcp", inboundAddress(g, in.port))
	if err != nil {
		return nil
	}
	_ = probe.Close()
	return fmt.Errorf("%s端口 %d 未监听", in.name, in.port)
}
