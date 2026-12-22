package webhost

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"clashx/core/internal/cxcore"

	"github.com/metacubex/mihomo/constant"
	"go.yaml.in/yaml/v3"
)

const defaultWebConfig = `mixed-port: 7890
allow-lan: false
mode: rule
log-level: info
dns:
  enable: true
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/16
  default-nameserver: [223.5.5.5, 119.29.29.29]
  nameserver: [https://doh.pub/dns-query, https://dns.alidns.com/dns-query]
` + defaultWebTunConfig + `proxy-groups:
  - name: 默认代理
    type: select
    proxies:
      - DIRECT
rules:
  - DOMAIN-SUFFIX,local,DIRECT
  - IP-CIDR,127.0.0.0/8,DIRECT,no-resolve
  - IP-CIDR,10.0.0.0/8,DIRECT,no-resolve
  - IP-CIDR,172.16.0.0/12,DIRECT,no-resolve
  - IP-CIDR,192.168.0.0/16,DIRECT,no-resolve
  - MATCH,DIRECT
`

const defaultWebTunConfig = `tun:
  enable: true
  stack: mixed
  auto-route: true
  auto-detect-interface: true
  dns-hijack:
    - any:53
`

// Only supply a missing TUN block. In particular, process lookup is up to Mihomo.
func ensureWebDefaults(raw []byte) []byte {
	var document yaml.Node
	d := yaml.NewDecoder(bytes.NewReader(raw))
	if d.Decode(&document) != nil || d.Decode(new(yaml.Node)) != io.EOF ||
		len(document.Content) != 1 || document.Content[0].Kind != yaml.MappingNode {
		return raw
	}
	// Decoding just this field also finds a TUN block supplied by a YAML
	// merge key. Never replace an inherited opt-out with the host default.
	var provided struct {
		Tun yaml.Node `yaml:"tun"`
	}
	if document.Decode(&provided) != nil || provided.Tun.Kind != 0 {
		return raw
	}
	content := document.Content[0].Content
	var defaults yaml.Node
	if err := yaml.Unmarshal([]byte(defaultWebTunConfig), &defaults); err != nil {
		panic(err)
	}
	document.Content[0].Content = append(content, defaults.Content[0].Content...)
	merged, err := yaml.Marshal(&document)
	if err != nil {
		return raw
	}
	return merged
}

func randomToken(byteLen int) string {
	buf := make([]byte, byteLen)
	rand.Read(buf)
	return hex.EncodeToString(buf)
}

func envOr(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}

const activeConfigName = "active.yaml"

func startupConfigPath(home, explicit string) (string, error) {
	if explicit != "" {
		return filepath.Abs(explicit)
	}
	active := filepath.Join(home, activeConfigName)
	if info, err := os.Lstat(active); err == nil {
		if !info.Mode().IsRegular() {
			return "", fmt.Errorf("%s 不是普通文件", active)
		}
		return active, nil
	} else if !os.IsNotExist(err) {
		return "", err
	}
	initial := filepath.Join(home, "config.yaml")
	info, err := os.Lstat(initial)
	if os.IsNotExist(err) {
		file, err := os.OpenFile(initial, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
		if err != nil {
			return "", err
		}
		_, err = file.WriteString(defaultWebConfig)
		if closeErr := file.Close(); err == nil {
			err = closeErr
		}
		if err != nil {
			return "", err
		}
	} else if err != nil {
		return "", err
	} else if !info.Mode().IsRegular() {
		return "", fmt.Errorf("%s 不是普通文件", initial)
	}
	return initial, nil
}

func webStartup(home, explicit string) (store *cxcore.WebProfiles, configPath string, fallback []byte, err error) {
	store, err = cxcore.OpenWebProfiles(home, explicit != "", validStoredSubscriptionURL)
	if err != nil {
		return nil, "", nil, err
	}
	if store.HasRuntime() {
		return store, filepath.Join(home, cxcore.ProfilesFile), nil, nil
	}
	configPath, err = startupConfigPath(home, explicit)
	if err != nil {
		return nil, "", nil, err
	}
	fallback, err = cxcore.ReadRuntimeFile(configPath)
	if err == nil && (explicit != "" || configPath != filepath.Join(home, activeConfigName)) {
		fallback = ensureWebDefaults(fallback)
	}
	return store, configPath, fallback, err
}

// Run serves an embedded Flutter build and the local core until shutdown.
func Run(args []string, files fs.FS) int {
	flags := flag.NewFlagSet("clashx-web", flag.ContinueOnError)
	listen := flags.String("listen", envOr("CLASHX_WEB_LISTEN", ":8080"), "Web listen address (env CLASHX_WEB_LISTEN)")
	homeFlag := flags.String("home", envOr("CLASHX_HOME", ""), "data directory (env CLASHX_HOME)")
	configFlag := flags.String("config", envOr("CLASHX_CONFIG", ""), "Mihomo config file (env CLASHX_CONFIG)")
	publicURL := flags.String("public-url", envOr("CLASHX_PUBLIC_URL", ""), "public login URL and trusted reverse-proxy origin (env CLASHX_PUBLIC_URL)")
	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return 0
		}
		return 2
	}
	if flags.NArg() != 0 {
		flags.Usage()
		return 2
	}
	trimmedPublicURL := strings.TrimRight(strings.TrimSpace(*publicURL), "/")
	if trimmedPublicURL != "" && canonicalOrigin(trimmedPublicURL) == "" {
		fmt.Fprintf(os.Stderr, "INIT_ERROR: invalid public URL %q: expected http(s)://host[:port]\n", *publicURL)
		return 2
	}

	home := *homeFlag
	if home == "" {
		if dir, err := os.UserConfigDir(); err == nil {
			home = filepath.Join(dir, "ClashX")
		} else {
			home = filepath.Join(".", "clashx-data")
		}
	}
	absHome, err := filepath.Abs(home)
	if err != nil {
		fmt.Fprintf(os.Stderr, "INIT_ERROR: invalid home directory: %v\n", err)
		return 2
	}
	if err := os.MkdirAll(absHome, 0o700); err != nil {
		fmt.Fprintf(os.Stderr, "INIT_ERROR: cannot create home directory: %v\n", err)
		return 2
	}

	profiles, configPath, raw, err := webStartup(absHome, *configFlag)
	if err != nil {
		fmt.Fprintf(os.Stderr, "INIT_ERROR: cannot prepare config: %v\n", err)
		return 2
	}

	loginSecret := strings.TrimSpace(os.Getenv("CLASHX_SECRET"))
	generatedSecret := false
	if loginSecret == "" {
		loginSecret = randomToken(16)
		generatedSecret = true
	}

	// Pick a free loopback port for the internal Mihomo controller.
	probe, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		fmt.Fprintf(os.Stderr, "INIT_ERROR: cannot allocate controller port: %v\n", err)
		return 2
	}
	corePort := probe.Addr().(*net.TCPAddr).Port
	_ = probe.Close()
	coreAddr := fmt.Sprintf("127.0.0.1:%d", corePort)
	coreSecret := randomToken(24)

	if err := cxcore.EnsureGeodata(absHome); err != nil {
		fmt.Fprintf(os.Stderr, "WARN: seed geodata failed: %v\n", err)
	}
	constant.SetHomeDir(absHome)
	if profiles.HasRuntime() {
		// The JSON library is not a Mihomo path configuration.
		constant.SetConfig(filepath.Join(absHome, "config.yaml"))
	} else {
		constant.SetConfig(configPath)
	}
	if err := profiles.Start(raw, coreAddr, coreSecret); err != nil {
		fmt.Fprintf(os.Stderr, "INIT_ERROR: %v\n", err)
		return 2
	}

	ln, err := net.Listen("tcp", *listen)
	if err != nil {
		fmt.Fprintf(os.Stderr, "INIT_ERROR: Web 监听失败 (%s): %v\n", *listen, err)
		cxcore.Shutdown()
		return 2
	}
	handler := newHandler(options{
		Files:       files,
		CoreAddr:    coreAddr,
		CoreSecret:  coreSecret,
		LoginSecret: loginSecret,
		PublicURL:   trimmedPublicURL,
		Profiles:    profiles,
	})
	server := &http.Server{
		Handler:           handler,
		ReadHeaderTimeout: 10 * time.Second, ReadTimeout: 45 * time.Second,
		IdleTimeout: 120 * time.Second,
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	// Cancel upstream HTTP streams before Shutdown waits for their handlers.
	server.BaseContext = func(net.Listener) context.Context { return ctx }
	serveErr := make(chan error, 1)
	go func() { serveErr <- server.Serve(ln) }()

	port := ln.Addr().(*net.TCPAddr).Port
	baseURL := trimmedPublicURL
	if baseURL == "" {
		host := ""
		if tcp, ok := ln.Addr().(*net.TCPAddr); ok && tcp.IP != nil && !tcp.IP.IsUnspecified() {
			host = tcp.IP.String()
		}
		if host == "" {
			host = "127.0.0.1"
			if ips := cxcore.LANIPs(); len(ips) > 0 {
				host = ips[0]
			}
		}
		baseURL = "http://" + net.JoinHostPort(host, fmt.Sprint(port))
	}

	fmt.Println()
	fmt.Println("============================================================")
	fmt.Println(" Clash-X Web 控制台已启动")
	fmt.Printf(" 监听地址   : %s\n", ln.Addr().String())
	fmt.Printf(" 配置目录   : %s\n", absHome)
	fmt.Printf(" 配置文件   : %s\n", configPath)
	if generatedSecret {
		fmt.Println(" 登录密钥   : 未设置环境变量 CLASHX_SECRET，已自动生成随机密钥（重启后会变化）")
	} else {
		fmt.Println(" 登录密钥   : 来自环境变量 CLASHX_SECRET")
	}
	fmt.Printf(" 登录链接 (Login URL): %s\n", loginURL(baseURL, loginSecret))
	if *publicURL == "" {
		fmt.Printf(" 本机链接   : %s\n", loginURL(fmt.Sprintf("http://127.0.0.1:%d", port), loginSecret))
	}
	fmt.Println(" 打开登录链接会自动写入登录 Cookie，之后直接访问控制台即可")
	fmt.Println("============================================================")

	defer cxcore.Shutdown()
	select {
	case err := <-serveErr:
		fmt.Fprintf(os.Stderr, "Web 服务错误: %v\n", err)
		return 1
	case <-ctx.Done():
		deadline, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		if err := server.Shutdown(deadline); err != nil {
			_ = server.Close()
			fmt.Fprintf(os.Stderr, "Web 服务关闭失败: %v\n", err)
			return 1
		}
		return 0
	}
}
