package cxcore

import (
	"os"
	"path/filepath"
	"testing"

	C "github.com/metacubex/mihomo/constant"
)

func TestStartupFileIdentityAndBounds(t *testing.T) {
	home := t.TempDir()
	name := filepath.Join(home, "profile.yaml")
	if err := os.WriteFile(name, []byte("mode: rule"), 0o600); err != nil {
		t.Fatal(err)
	}
	if data, err := ReadRuntimeFile(name); err != nil || string(data) != "mode: rule" {
		t.Fatalf("regular startup file: %v", err)
	}
	root, err := os.OpenRoot(home)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	before, err := root.Lstat("profile.yaml")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(name, name+".old"); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(name, []byte("mode: rule"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := readRegularFile(root, "profile.yaml", before, maxControllerBody, false); err == nil {
		t.Fatal("read a different file than the one checked")
	}
	if err := os.Truncate(name, maxControllerBody+1); err != nil {
		t.Fatal(err)
	}
	if _, err := ReadRuntimeFile(name); err == nil {
		t.Fatal("accepted oversized startup YAML")
	}
	if _, err := ReadRuntimeFile(home); err == nil {
		t.Fatal("accepted a directory as YAML")
	}
	if err := os.Symlink(name+".old", name+".link"); err == nil {
		if _, err := ReadRuntimeFile(name + ".link"); err == nil {
			t.Fatal("accepted a symlink as YAML")
		}
	}
}

func TestRuntimeRejectsUIInstallerAndReservedProviderCaches(t *testing.T) {
	home := t.TempDir()
	oldHome, oldConfig := C.Path.HomeDir(), C.Path.Config()
	C.SetHomeDir(home)
	C.SetConfig(filepath.Join(home, "custom.yaml"))
	t.Cleanup(func() { C.SetHomeDir(oldHome); C.SetConfig(oldConfig) })
	for _, data := range []string{"external-ui: ui", "external-ui-name: dashboard", "<<: {external-ui-name: dashboard}"} {
		raw, err := decodeRuntime([]byte(data))
		if err != nil || validateRuntime(raw, home) == nil {
			t.Errorf("UI installer policy: %s, decode error %v", data, err)
		}
	}
	for _, path := range []string{"GeoSite.dat", "GeoIP.dat", "GEOIP.metadb", "Country.mmdb", "geoip.db", "ASN.mmdb", "BundleMRS.7z", "cache.db", "./custom.yaml", "profiles.json", ".control-test/credential", ".cx-test.tmp"} {
		for _, key := range []string{"proxy-providers", "rule-providers"} {
			raw, err := decodeRuntime([]byte(key + ": {a: {type: http, PATH: '" + path + "'}}"))
			if err != nil || validateRuntime(raw, home) == nil {
				t.Errorf("%s allowed %s or failed to decode: %v", key, path, err)
			}
		}
	}
	// A trusted local mirror, LAN config, and locally chosen HTTP cache are
	// not subscription payloads. Exercise validation only, never apply them.
	local, err := decodeRuntime([]byte("allow-lan: true\ngeox-url: {geoip: 'https://mirror.example/db'}\nrule-providers: {ok: {type: http, url: 'http://rules.lan/list', path: rules/local.yaml}}"))
	if err != nil || validateRuntime(local, home) != nil {
		t.Fatal("blocked explicit local settings")
	}
	const provider = "https://provider.example/list"
	raw, err := decodeRuntime([]byte("proxy-providers: {a: {type: http, url: '" + provider + "'}}"))
	if err != nil || validateRuntime(raw, home) != nil || !safeProviderPath(home, "./rules/GeoSite.dat") {
		t.Fatal("ordinary caches or nested, non-managed files rejected")
	}
	if err := os.Mkdir(filepath.Join(home, "proxies"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(home, "GeoSite.dat"), C.Path.GetPathByHash("proxies", provider)); err == nil {
		if validateRuntime(raw, home) == nil {
			t.Fatal("automatic provider cache followed a link")
		}
	}
}

func TestWebRestartChecksSavedSubscriptionBeforeParsing(t *testing.T) {
	url := "https://provider.example/sub"
	s := WebProfiles{home: t.TempDir()}
	s.state.Profiles = []webProfile{{ID: "active", URL: &url}}
	s.state.ActiveID = "active"
	s.state.Runtime = "geox-url: {asn: 'https://geo.example/db'}\nmode: rule"
	if err := s.Start(nil, "127.0.0.1:65536", "test"); err != errInvalidProfiles {
		t.Fatalf("saved subscription reached controller startup: %v", err)
	}
}

func TestWebSubscriptionRuntimeChecksBeforeConstruction(t *testing.T) {
	s := WebProfiles{home: t.TempDir(), validURL: func(url string, _ bool) bool { return url == "https://provider.example/list" }}
	for _, tc := range []struct {
		yaml  string
		allow bool
	}{
		{"mode: rule", true},
		{"tun: {enable: true}", true}, // explicitly enabled via PATCH
		{"tun: {enable: false, stack: mixed, dns-hijack: ['any:53']}", true},
		{"tun: {enable: true, stack: mixed, dns-hijack: ['any:53'], auto-route: true, auto-detect-interface: true}", true},
		{"tun: {enable: false, auto-redirect: true}", false},
		{"<<: {allow-lan: true}", false},
		{"external-controller-pipe: test", false},
		{"external-ui-url: 'https://ui.example/download'", false},
		{"geox-url: {asn: 'https://geo.example/db'}", false},
		{"geo-auto-update: true", false},
		{"interface-name: test", false},
		{"routing-mark: 3", false},
		{"ntp: {enable: true}", false},
		{"dns: {listen: '127.0.0.1:53'}", false},
		{"proxy-providers: {a: {type: http, url: 'https://provider.example/list'}}", true},
		{"proxy-providers: {a: {type: http, url: 'https://provider.example/list', Path: local.yaml}}", false},
		{"proxy-providers: {a: {Type: http, url: 'https://provider.example/list', Path: local.yaml}}", false},
		{"proxy-providers: {a: {type: http, url: 'https://provider.example/list', URL: 'http://127.0.0.1/list'}}", false},
		{"proxy-providers: {a: {type: inline, Type: http, url: 'https://provider.example/list'}}", false},
		{"rule-providers: {a: {type: http, url: 'http://localhost/list'}}", false},
		{"rule-providers: {a: {type: file, path: ./rules/custom.yaml}}", true},
		{"rule-providers: {a: {type: file, path: ./rules/custom.yaml, Path: profiles.json}}", false},
	} {
		raw, err := decodeRuntime([]byte(tc.yaml))
		if err != nil || s.validSubscriptionRuntime(raw) != tc.allow {
			t.Errorf("%s: want allowed=%t, decode error %v", tc.yaml, tc.allow, err)
		}
	}
	for _, node := range []map[string]any{
		{"type": "http", "url": "https://provider.example/list", "URL": "http://127.0.0.1/list"},
		{"type": "file", "path": "./rules/custom.yaml", "Path": "profiles.json"},
		{"type": "inline", "Type": "http", "url": "https://provider.example/list"},
	} {
		if s.validProvider(node, false) {
			t.Errorf("validProvider accepted ambiguous case-folded fields: %v", node)
		}
	}
}
