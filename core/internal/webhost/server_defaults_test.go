package webhost

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"testing/fstest"

	"go.yaml.in/yaml/v3"
)

func decodeTopLevel(t *testing.T, raw []byte) map[string]any {
	t.Helper()
	var out map[string]any
	if err := yaml.Unmarshal(raw, &out); err != nil {
		t.Fatalf("invalid YAML: %v\n%s", err, raw)
	}
	return out
}

func TestEnsureWebDefaultsEnablesOnlyTun(t *testing.T) {
	legacy := []byte("mixed-port: 7890\nmode: rule\nrules:\n  - MATCH,DIRECT\n")
	merged := decodeTopLevel(t, ensureWebDefaults(legacy))
	tun, ok := merged["tun"].(map[string]any)
	if !ok {
		t.Fatalf("tun missing: %#v", merged)
	}
	if tun["enable"] != true || tun["stack"] != "mixed" || tun["auto-route"] != true || tun["auto-detect-interface"] != true {
		t.Fatalf("unexpected tun defaults: %#v", tun)
	}
	if _, exists := merged["find-process-mode"]; exists {
		t.Fatalf("find-process-mode = %#v", merged["find-process-mode"])
	}
	if merged["mixed-port"] != 7890 || merged["rules"] == nil {
		t.Fatalf("existing settings changed: %#v", merged)
	}
}

func TestEnsureWebDefaultsPreservesExplicitValues(t *testing.T) {
	raw := []byte("mixed-port: 7890\nfind-process-mode: strict\ntun:\n  enable: false\nrules: [MATCH,DIRECT]\n")
	merged := string(ensureWebDefaults(raw))
	if merged != string(raw) {
		t.Fatalf("explicit config changed:\n%s", merged)
	}
	parsed := decodeTopLevel(t, []byte(merged))
	if parsed["find-process-mode"] != "strict" || parsed["tun"].(map[string]any)["enable"] != false {
		t.Fatalf("explicit values lost: %#v", parsed)
	}
}

func TestEnsureWebDefaultsPreservesInheritedTun(t *testing.T) {
	for _, raw := range []string{
		"base: &base {tun: {enable: false}}\n<<: *base\nmode: direct\n",
		"<<: [{tun: {enable: false}}, {mode: rule}]\n",
		"mode: rule\ntun: null\n",
	} {
		if got := string(ensureWebDefaults([]byte(raw))); got != raw {
			t.Errorf("overwrote a configured TUN: %s", got)
		}
	}
}

func TestDefaultWebConfigIncludesHostDefaults(t *testing.T) {
	parsed := decodeTopLevel(t, []byte(defaultWebConfig))
	if _, exists := parsed["find-process-mode"]; exists {
		t.Fatalf("find-process-mode = %#v", parsed["find-process-mode"])
	}
	tun := parsed["tun"].(map[string]any)
	if tun["enable"] != true || !strings.Contains(defaultWebConfig, "any:53") {
		t.Fatalf("default tun = %#v", tun)
	}
	if got := string(ensureWebDefaults([]byte(defaultWebConfig))); got != defaultWebConfig {
		t.Fatal("complete default config should not be modified")
	}
}

func TestWebStartupConfigPrecedence(t *testing.T) {
	home := t.TempDir()
	initial := filepath.Join(home, "config.yaml")
	active := filepath.Join(home, "active.yaml")
	check := func(explicit, want string) {
		t.Helper()
		got, err := startupConfigPath(home, explicit)
		if err != nil || got != want {
			t.Fatalf("startup config = %q, %v; want %q", got, err, want)
		}
	}
	check("", initial)
	if err := os.WriteFile(active, []byte("rules: []"), 0o600); err != nil {
		t.Fatal(err)
	}
	check("", active)
	check(initial, initial)
	if err := os.Remove(active); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(initial, active); err != nil {
		t.Fatal(err)
	}
	if _, err := startupConfigPath(home, ""); err == nil {
		t.Fatal("accepted symlink as managed config")
	}
}

func TestWebStartupBoundsExplicitYAML(t *testing.T) {
	home := t.TempDir()
	name := filepath.Join(home, "custom.yaml")
	if err := os.WriteFile(name, []byte("mode: rule"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Truncate(name, (16<<20)+1); err != nil {
		t.Fatal(err)
	}
	if _, _, _, err := webStartup(home, name); err == nil {
		t.Fatal("accepted oversized --config before merging Web defaults")
	}
}

func TestDefaultsPreserveFlowAndTerminatedDocuments(t *testing.T) {
	for _, raw := range []string{"{mixed-port: 0, mode: direct}", "---\nmixed-port: 0\nmode: direct\n...\n"} {
		parsed := decodeTopLevel(t, ensureWebDefaults([]byte(raw)))
		if parsed["mixed-port"] != 0 || parsed["mode"] != "direct" || parsed["tun"].(map[string]any)["enable"] != true {
			t.Fatal("invalid merged defaults")
		}
	}
}

func TestRunRejectsInvalidPublicURL(t *testing.T) {
	for _, raw := range []string{
		"proxy.example.org",
		"ftp://proxy.example.org",
		"https://proxy.example.org/clashx",
		"https://proxy.example.org?token=abc",
	} {
		if code := Run([]string{"--public-url", raw}, fstest.MapFS{}); code != 2 {
			t.Errorf("--public-url %q: got exit code %d, want 2", raw, code)
		}
	}
}
