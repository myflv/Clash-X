package cxcore

import (
	"reflect"
	"strings"

	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
)

// Inactive subscriptions must be checked without constructing adapters or
// fetching remote providers. The full Mihomo parser runs only on activation.
func (s *WebProfiles) validSubscription(fields map[string]any) bool {
	usable := false
	for name, section := range fields {
		switch strings.ToLower(name) {
		case "code", "error", "errors", "status", "success", "message":
			return false
		}
		if section == nil {
			continue // empty YAML sections do not count as a usable subscription
		}
		switch name {
		case "rules", "proxies", "proxy-groups":
			items, ok := section.([]any)
			if !ok {
				return false
			}
			for _, item := range items {
				if name == "rules" {
					if !validRule(asText(item)) {
						return false
					}
				} else if !namedEntry(item) {
					return false
				}
				usable = true
			}
		case "proxy-providers", "rule-providers":
			providers, ok := section.(map[string]any)
			if !ok {
				return false
			}
			for id, item := range providers {
				node, ok := item.(map[string]any)
				if !ok || strings.TrimSpace(id) == "" || !s.validProvider(node, name == "rule-providers") {
					return false
				}
				usable = true
			}
		}
	}
	return usable
}

// restrictedHostFields reports whether raw stays clear of host-level services
// that only the embedding app may configure: extra inbound listeners, tunnels,
// server protocols, DNS/NTP servers, authentication, interface/routing-mark
// overrides and every external-controller variant. The mobile runtime keeps
// the managed inbound ports and allow-lan/bind-address, which a local profile
// may legitimately request and the Dart builder already sanitizes for
// subscriptions; the Web subscription path allows none of them.
func restrictedHostFields(raw *config.RawConfig, mobile bool) bool {
	defaults := config.DefaultRawConfig()
	if !mobile && (raw.AllowLan || raw.Port != 0 || raw.SocksPort != 0 || raw.RedirPort != 0 || raw.TProxyPort != 0) {
		return false
	}
	if len(raw.Listeners) != 0 || len(raw.Tunnels) != 0 || raw.ShadowSocksConfig != "" || raw.VmessConfig != "" ||
		raw.TuicServer.Enable || raw.DNS.Listen != "" || len(raw.Authentication) != 0 || len(raw.SkipAuthPrefixes) != 0 {
		return false
	}
	if raw.NTP.Enable || raw.Interface != "" || raw.RoutingMark != 0 || raw.ExternalController != "" ||
		raw.ExternalControllerPipe != "" || raw.ExternalControllerUnix != "" || raw.ExternalControllerTLS != "" ||
		raw.ExternalControllerRoutingMark != 0 || raw.ExternalDohServer != "" || raw.Secret != "" ||
		!reflect.DeepEqual(raw.ExternalControllerCors, defaults.ExternalControllerCors) || !reflect.DeepEqual(raw.TLS, defaults.TLS) {
		return false
	}
	return true
}

// Check the effective document before ParseRawConfig, which installs GeoX URLs
// temporarily and can initialize providers and geodata while parsing rules.
func (s *WebProfiles) validSubscriptionRuntime(raw *config.RawConfig) bool {
	defaults := config.DefaultRawConfig()
	if !restrictedHostFields(raw, false) {
		return false
	}
	if raw.GeoAutoUpdate || raw.GeoXUrl != defaults.GeoXUrl || raw.ExternalUIURL != "" && raw.ExternalUIURL != defaults.ExternalUIURL {
		return false
	}
	// The Web client generates either an enable-only TUN block or its mixed
	// template. A later user PATCH can flip enable on either representation.
	tun := defaults.Tun
	tun.Enable = raw.Tun.Enable
	if raw.Tun.Stack == C.TunMixed {
		tun.Stack = C.TunMixed
		tun.DNSHijack = []string{"any:53"}
	}
	if !reflect.DeepEqual(raw.Tun, tun) {
		return false
	}
	for _, providers := range []map[string]map[string]any{raw.ProxyProvider, raw.RuleProvider} {
		for _, provider := range providers {
			if asText(provider["type"]) == "http" {
				path, ok := providerString(provider, "path")
				if !ok || path != "" {
					return false // only Mihomo may choose a subscription's HTTP cache path
				}
			}
			// Let Mihomo perform full validation of inline payloads. Files and
			// HTTP sources must pass the same policy as inactive subscriptions.
			if asText(provider["type"]) != "inline" && !s.validProvider(provider, false) {
				return false
			}
		}
	}
	return true
}

func namedEntry(item any) bool {
	row, ok := item.(map[string]any)
	return ok && strings.TrimSpace(asText(row["name"])) != "" && strings.TrimSpace(asText(row["type"])) != ""
}

func validRule(rule string) bool {
	kind, rest, ok := strings.Cut(rule, ",")
	if !ok || strings.TrimSpace(kind) == "" {
		return false
	}
	arg, target, _ := strings.Cut(rest, ",")
	return strings.TrimSpace(arg) != "" && (strings.EqualFold(strings.TrimSpace(kind), "MATCH") || strings.TrimSpace(target) != "")
}

func (s *WebProfiles) validProvider(node map[string]any, rules bool) bool {
	switch asText(node["type"]) {
	case "inline":
		items, _ := node["payload"].([]any)
		for _, item := range items {
			if rules && strings.TrimSpace(asText(item)) == "" || !rules && !namedEntry(item) {
				return false
			}
		}
		return len(items) > 0
	case "file":
		name := asText(node["path"])
		return strings.TrimSpace(name) != "" && safeProviderPath(s.home, name)
	case "http":
		return s.validURL(asText(node["url"]), true)
	default:
		return false
	}
}
