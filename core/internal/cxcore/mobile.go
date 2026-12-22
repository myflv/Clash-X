package cxcore

import (
	"context"
	"errors"
	"fmt"
	"net"
	"strconv"

	"github.com/metacubex/mihomo/adapter/inbound"
	"github.com/metacubex/mihomo/config"
	"github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/listener"
)

// ParseMobileConfig binds the controller and the current VpnService descriptor
// in memory, without writing it back to the reusable runtime file.
func ParseMobileConfig(data []byte, controller, secret string, fd int) (*config.Config, error) {
	if fd != 0 && fd <= 2 {
		return nil, fmt.Errorf("无效的 VPN 文件描述符: %d", fd)
	}
	raw, err := decodeRuntime(data)
	if err != nil {
		return nil, err
	}
	// The controller, secret and TUN block are host-owned and overwritten
	// below, so values in the file are inert. Everything else that could
	// open a host-level service is rejected, matching the Web subscription
	// policy: writing the runtime file directly must not bypass the Dart
	// sanitizer. Managed inbound ports and allow-lan/bind-address stay
	// available to local profiles.
	raw.ExternalController = ""
	raw.Secret = ""
	if !restrictedHostFields(raw, true) {
		return nil, errInvalidProfiles
	}
	raw.Tun.FileDescriptor = 0
	if err := validateRuntime(raw, constant.Path.HomeDir()); err != nil {
		return nil, err
	}
	raw.ExternalController = controller
	raw.Secret = secret
	raw.Tun = config.DefaultRawConfig().Tun
	raw.Tun.Enable = fd != 0
	raw.Tun.FileDescriptor = fd
	// Android installs routes through VpnService, not netlink.
	raw.Tun.AutoRoute = false
	raw.Tun.AutoDetectInterface = false
	raw.Tun.Stack = constant.TunMixed
	raw.Tun.DNSHijack = []string{"any:53"}
	return config.ParseRawConfig(raw)
}

// SelectMobileMixedPort runs only for a new engine, including VPN recovery.
// The reusable YAML always contains the request, never this choice. Apply still
// checks all listeners before and after Mihomo takes ownership of the sockets.
func SelectMobileMixedPort(cfg *config.Config) error {
	g := cfg.General
	if err := normalizeBind(g); err != nil {
		return err
	}
	if g.MixedPort < 1 || g.MixedPort > 65535 {
		g.MixedPort = 7890
	}
	// These listeners have not bound their sockets yet.
	reserved := map[int]bool{g.Port: true, g.SocksPort: true, g.RedirPort: true, g.TProxyPort: true}
	reserve := func(address string) {
		_, port, _ := net.SplitHostPort(address)
		n, _ := strconv.Atoi(port)
		reserved[n] = true
	}
	reserve(cfg.Controller.ExternalController)
	if dns := cfg.DNS; dns != nil && dns.Enable {
		reserve(dns.Listen)
	}
	if !reserved[g.MixedPort] && probePort(inboundAddress(g, g.MixedPort), true) == nil {
		return nil
	}

	// Ask the OS for an ephemeral TCP port and hold it while checking UDP on
	// the same address. Do not fall back through other preferences or 7890.
	lc := inbound.NewListenConfig()
	ctx := context.Background()
	for range 16 {
		tcp, err := lc.Listen(ctx, "tcp", inboundAddress(g, 0))
		if err != nil {
			return err
		}
		port := tcp.Addr().(*net.TCPAddr).Port
		if !reserved[port] {
			udp, err := lc.ListenPacket(ctx, "udp", inboundAddress(g, port))
			if err == nil {
				_ = udp.Close()
				_ = tcp.Close()
				g.MixedPort = port
				return nil
			}
		}
		_ = tcp.Close()
	}
	return errors.New("找不到可用的 TCP/UDP 混合代理端口")
}

// ApplyMobileConfig checks the listener after the synchronous apply. Mihomo
// logs TUN initialization errors and disables the listener without returning an error.
func ApplyMobileConfig(cfg *config.Config, networkHook func()) error {
	return startCore(cfg, true, networkHook, "", nil)
}

// ReloadMobileConfig runs only on the VpnService worker. The sole owner of
// the detached fd is the current listener; applying YAML must not close it.
func ReloadMobileConfig(name string) error {
	coreMu.Lock()
	defer coreMu.Unlock()
	ctrl := currentController
	if ctrl == nil || !ctrl.mobile {
		return errors.New("Android 内核尚未启动")
	}
	data, err := readConfigPath(name)
	if err != nil {
		return errors.New("无法读取待应用的配置")
	}
	active := ctrl.runtime.active
	tun := listener.LastTunConf
	cfg, err := ParseMobileConfig(data, active.Controller.ExternalController, active.Controller.Secret, tun.FileDescriptor)
	if err != nil {
		return errors.New("配置无效，已保留原配置")
	}
	// Publish the new request for the next real start, but do not move a live
	// listener. Mirror the runtime YAML builder for duplicate managed ports.
	g := cfg.General
	g.MixedPort = active.General.MixedPort
	for _, port := range []*int{&g.Port, &g.SocksPort, &g.RedirPort, &g.TProxyPort} {
		if *port == g.MixedPort {
			*port = 0
		}
	}
	// ReCreateTun compares its input against LastTunConf, not the options
	// normalized inside the running adapter. An exact match reuses the fd.
	cfg.General.Tun = tun
	if err := ctrl.runtime.replace(cfg, nil); err != nil {
		if errors.Is(err, errRestoreRuntime) {
			return errors.New("旧配置恢复失败，请重新连接内核")
		}
		return errors.New("配置或端口不可用，已保留原配置")
	}
	return nil
}
