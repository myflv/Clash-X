package cxcore

import (
	"fmt"
	"net"
	"os"
	"path/filepath"
	"slices"
	"testing"

	"github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/listener"
)

func TestMobileConfigUsesOnlyCurrentDescriptor(t *testing.T) {
	home := t.TempDir()
	constant.SetHomeDir(home)
	constant.SetConfig(filepath.Join(home, "runtime.yaml"))
	data := []byte(`
mixed-port: 7890
mode: global
ipv6: false
tun: {enable: true, file-descriptor: 71, auto-route: true, auto-detect-interface: true}
dns: {enable: true, enhanced-mode: fake-ip, fake-ip-range: 198.18.0.1/16}
rules: ["MATCH,DIRECT"]
`)
	for _, fd := range []int{0, 42, 0} {
		cfg, err := ParseMobileConfig(data, "127.0.0.1:9090", "test", fd)
		if err != nil {
			t.Fatal(err)
		}
		if cfg.Controller.ExternalController != "127.0.0.1:9090" || cfg.Controller.Secret != "test" || cfg.General.MixedPort != 7890 {
			t.Fatal("unexpected controller or mixed port")
		}
		tun := cfg.General.Tun
		if tun.Enable != (fd != 0) || tun.FileDescriptor != fd || tun.AutoRoute || tun.AutoDetectInterface {
			t.Fatalf("unexpected TUN for fd=%d: %+v", fd, tun)
		}
		if tun.Stack != constant.TunMixed || !slices.Equal(tun.DNSHijack, []string{"any:53"}) || tun.Inet4Address[0].String() != "198.18.0.1/30" {
			t.Fatalf("unexpected Android network settings: %+v", tun)
		}
	}
	for _, fd := range []int{-1, 1, 2} {
		if _, err := ParseMobileConfig(data, "127.0.0.1:9090", "test", fd); err == nil {
			t.Fatalf("accepted invalid descriptor %d", fd)
		}
	}
}

func TestMobileRejectsHostLevelFields(t *testing.T) {
	home := t.TempDir()
	constant.SetHomeDir(home)
	constant.SetConfig(filepath.Join(home, "runtime.yaml"))
	base := "mixed-port: 7890\nmode: rule\nrules: [\"MATCH,DIRECT\"]\n"
	for name, extra := range map[string]string{
		"listeners":                "listeners: [{name: extra, type: mixed, port: 1080}]\n",
		"tunnels":                  "tunnels: [{network: [tcp], address: 127.0.0.1:1080, target: example.com:80}]\n",
		"ss-config":                "ss-config: 1080\n",
		"vmess-config":             "vmess-config: 1080\n",
		"tuic-server":              "tuic-server: {enable: true, listen: 127.0.0.1:1080}\n",
		"dns listen":               "dns: {enable: true, listen: 127.0.0.1:1053}\n",
		"authentication":           "authentication: [user:pass]\n",
		"skip-auth-prefixes":       "skip-auth-prefixes: [127.0.0.0/8]\n",
		"ntp":                      "ntp: {enable: true}\n",
		"interface-name":           "interface-name: wlan0\n",
		"routing-mark":             "routing-mark: 233\n",
		"external-controller-tls":  "external-controller-tls: 127.0.0.1:9443\n",
		"external-controller-unix": "external-controller-unix: /tmp/clashx.sock\n",
		"external-controller-pipe": "external-controller-pipe: clashx\n",
		"external-controller-cors": "external-controller-cors: {allow-origins: ['https://example.com']}\n",
		"external-controller-mark": "external-controller-routing-mark: 233\n",
		"external-doh-server":      "external-doh-server: /dns-query\n",
		"tls":                      "tls: {certificate: cert.pem, private-key: key.pem}\n",
	} {
		if _, err := ParseMobileConfig([]byte(base+extra), "127.0.0.1:9090", "test", 0); err == nil {
			t.Errorf("accepted host-level field %s", name)
		}
	}
	// Host-owned fields in the file are overwritten, never honored.
	cfg, err := ParseMobileConfig([]byte(base+"external-controller: 0.0.0.0:9999\nsecret: attacker\n"), "127.0.0.1:9090", "test", 0)
	if err != nil {
		t.Fatal(err)
	}
	if cfg.Controller.ExternalController != "127.0.0.1:9090" || cfg.Controller.Secret != "test" {
		t.Fatal("file controller or secret was honored")
	}
	// Managed inbound ports and LAN sharing remain available to local profiles.
	if _, err := ParseMobileConfig([]byte(base+"port: 7891\nsocks-port: 7892\nallow-lan: true\nbind-address: 127.0.0.2\n"), "127.0.0.1:9090", "test", 0); err != nil {
		t.Fatalf("rejected managed mobile runtime: %v", err)
	}
}

func TestMobileRejectsEmptyAndNonMappingConfig(t *testing.T) {
	for _, data := range []string{"", "  ", "# not a config\n", "null", "~", "{}", "[]", "rules: [", "mode: rule\n---\nmode: direct", "proxy-providers: {bad: {path: runtime-local.yaml}}"} {
		if _, err := ParseMobileConfig([]byte(data), "127.0.0.1:9090", "test", 0); err == nil {
			t.Errorf("accepted %q", data)
		}
	}
}

func TestMobileTunFailureIsReportedAndLocalCoreCanRecover(t *testing.T) {
	home := t.TempDir()
	constant.SetHomeDir(home)
	constant.SetConfig(filepath.Join(home, "runtime.yaml"))
	t.Cleanup(StopAll)
	data := []byte("mode: rule\nrules: [\"MATCH,DIRECT\"]\n")
	file, err := os.Open(os.DevNull)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	port := freePort(t)
	addr := fmt.Sprintf("127.0.0.1:%d", port)
	cfg, err := ParseMobileConfig(data, addr, "test", int(file.Fd()))
	if err != nil {
		t.Fatal(err)
	}
	// Trigger a real listener error before sing-tun takes ownership of the fd.
	cfg.General.Tun.DNSHijack = []string{"invalid-address"}
	if err := ApplyMobileConfig(cfg, nil); err == nil {
		t.Fatal("reported VPN success without a working TUN listener")
	}
	local, err := ParseMobileConfig(data, addr, "test", 0)
	if err != nil {
		t.Fatal(err)
	}
	local.General.MixedPort = freePort(t)
	if err := ApplyMobileConfig(local, nil); err != nil {
		t.Fatal(err)
	}
	if listener.GetTunConf().Enable || listener.GetPorts().MixedPort != local.General.MixedPort {
		t.Fatal("local-only core did not recover after failed VPN start")
	}
	if _, err := getVersion(port, "wrong"); err == nil {
		t.Fatal("controller accepted an invalid secret")
	}
	waitVersion(t, port, "test")
}

func TestMobileServiceReloadKeepsEndpointAndPreviousConfiguration(t *testing.T) {
	home := t.TempDir()
	constant.SetHomeDir(home)
	path := filepath.Join(home, "candidate.yaml")
	constant.SetConfig(path)
	port, mixed := freePort(t), freePort(t)
	addr := fmt.Sprintf("127.0.0.1:%d", port)
	initial := fmt.Sprintf("mixed-port: %d\nmode: rule\nrules: [\"MATCH,DIRECT\"]\n", mixed)
	cfg, err := ParseMobileConfig([]byte(initial), addr, "test", 0)
	if err != nil {
		t.Fatal(err)
	}
	if err := ApplyMobileConfig(cfg, nil); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(StopAll)
	waitVersion(t, port, "test")
	owner := currentController
	replace := func(data string) error {
		t.Helper()
		if err := os.WriteFile(path, []byte(data), 0600); err != nil {
			t.Fatal(err)
		}
		return ReloadMobileConfig(path)
	}
	if err := replace(fmt.Sprintf("mixed-port: %d\nmode: direct\nport: %d\ntun: {enable: true, file-descriptor: 71}\nrules: [\"MATCH,DIRECT\"]", port, mixed)); err != nil {
		t.Fatal(err)
	}
	for _, bad := range []string{"rules: [", "mixed-port: 0\nproxy-providers: {a: {path: runtime.yaml}}"} {
		if replace(bad) == nil {
			t.Fatal("invalid reload accepted")
		}
	}
	if resp, _ := controlRequest(t, "PATCH", "http://"+addr+"/configs", "test", []byte(`{"mode":"global"}`)); resp.StatusCode != 403 {
		t.Fatal("direct config command accepted on Android")
	}
	if currentController != owner || listener.GetTunConf().Enable || owner.runtime.active.General.Mode.String() != "direct" || listener.GetPorts().MixedPort != mixed {
		t.Fatal("mobile service or accepted runtime was lost")
	}
	waitVersion(t, port, "test")
	if err := replace(initial); err != nil {
		t.Fatal(err)
	}
	assertMixedBound(t, mixed)
}

func TestMobileStartReselectsPortOnlyOnNewEngine(t *testing.T) {
	for _, protocol := range []string{"tcp", "udp"} {
		t.Run(protocol, func(t *testing.T) {
			home := t.TempDir()
			path := filepath.Join(home, "runtime.yaml")
			constant.SetHomeDir(home)
			constant.SetConfig(path)
			t.Cleanup(StopAll)

			tcp, err := net.Listen("tcp4", "127.0.0.1:0")
			if err != nil {
				t.Fatal(err)
			}
			defer tcp.Close()
			requested := tcp.Addr().(*net.TCPAddr).Port
			controller := fmt.Sprintf("127.0.0.1:%d", freePort(t))
			release := tcp.Close
			if protocol == "udp" {
				udp, err := net.ListenPacket("udp4", tcp.Addr().String())
				if err != nil {
					t.Fatal(err)
				}
				defer udp.Close()
				release = udp.Close
				_ = tcp.Close()
			}
			profile := fmt.Sprintf("mixed-port: %d\nmode: rule\nrules: [\"MATCH,DIRECT\"]\n", requested)
			if err := os.WriteFile(path, []byte(profile), 0600); err != nil {
				t.Fatal(err)
			}
			start := func() int {
				t.Helper()
				data, err := ReadRuntimeFile(path)
				if err != nil || string(data) != profile {
					t.Fatalf("request on disk changed: %q (%v)", data, err)
				}
				cfg, err := ParseMobileConfig(data, controller, "test", 0)
				if err != nil {
					t.Fatal(err)
				}
				if err := SelectMobileMixedPort(cfg); err != nil {
					t.Fatal(err)
				}
				if err := ApplyMobileConfig(cfg, nil); err != nil {
					t.Fatal(err)
				}
				port := listener.GetPorts().MixedPort
				if port != cfg.General.MixedPort || port < 1 {
					t.Fatalf("selected %d, got %d", cfg.General.MixedPort, port)
				}
				assertMixedBound(t, port)
				if probe, err := net.ListenPacket("udp4", fmt.Sprintf("127.0.0.1:%d", port)); err == nil {
					_ = probe.Close()
					t.Fatalf("missing UDP listener on %d", port)
				}
				return port
			}
			actual := start()
			if actual == requested || actual == 7890 {
				t.Fatalf("expected ephemeral port on %s conflict, got %d", protocol, actual)
			}
			if err := release(); err != nil {
				t.Fatal(err)
			}
			if err := ReloadMobileConfig(path); err != nil || listener.GetPorts().MixedPort != actual {
				t.Fatalf("reload moved live port or failed: %v", err)
			}
			StopAll()
			// Simulate another process taking the obsolete allocation.
			busy, err := net.Listen("tcp4", fmt.Sprintf("127.0.0.1:%d", actual))
			if err != nil {
				t.Fatal(err)
			}
			defer busy.Close()
			if port := start(); port != requested {
				t.Fatalf("restart selected %d instead of %d", port, requested)
			}
		})
	}
}

func TestMobileSelectionUsesEffectiveBindAddress(t *testing.T) {
	busy, err := net.Listen("tcp4", "127.0.0.2:0")
	if err != nil {
		t.Skip("second loopback address unavailable")
	}
	defer busy.Close()
	port := busy.Addr().(*net.TCPAddr).Port
	if probePort(fmt.Sprintf("127.0.0.1:%d", port), true) != nil {
		t.Skip("loopback comparison port already occupied")
	}
	home := t.TempDir()
	constant.SetHomeDir(home)
	constant.SetConfig(filepath.Join(home, "runtime.yaml"))
	for _, lan := range []bool{false, true} {
		data := fmt.Sprintf("mixed-port: %d\nallow-lan: %t\nbind-address: 127.0.0.2\nmode: rule", port, lan)
		cfg, err := ParseMobileConfig([]byte(data), "127.0.0.1:9090", "test", 0)
		if err != nil {
			t.Fatal(err)
		}
		if err := SelectMobileMixedPort(cfg); err != nil || (cfg.General.MixedPort != port) != lan {
			t.Fatalf("allow-lan=%t chose %d for %d: %v", lan, cfg.General.MixedPort, port, err)
		}
	}
}

func TestMobileStartDefaultAndReservedPorts(t *testing.T) {
	home := t.TempDir()
	constant.SetHomeDir(home)
	constant.SetConfig(filepath.Join(home, "runtime.yaml"))
	for _, request := range []int{0, -1, 65536} {
		cfg, err := ParseMobileConfig([]byte(fmt.Sprintf("mixed-port: %d\nmode: rule", request)), "127.0.0.1:9090", "test", 0)
		if err != nil {
			t.Fatal(err)
		}
		defaultFree := probePort("127.0.0.1:7890", true) == nil
		if err := SelectMobileMixedPort(cfg); err != nil || (cfg.General.MixedPort == 7890) != defaultFree {
			t.Fatalf("request %d chose %d, default available: %t, error: %v", request, cfg.General.MixedPort, defaultFree, err)
		}
	}
	port := freePort(t)
	controller := fmt.Sprintf("127.0.0.1:%d", port)
	cfg, err := ParseMobileConfig([]byte(fmt.Sprintf("mixed-port: %d\nmode: rule", port)), controller, "test", 0)
	if err != nil {
		t.Fatal(err)
	}
	if err := SelectMobileMixedPort(cfg); err != nil || cfg.General.MixedPort == port {
		t.Fatalf("controller conflict not avoided: %v", err)
	}
}
