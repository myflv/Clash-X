package cxcore

import (
	"encoding/json"
	"fmt"
	"net/http"
	"testing"
	"time"

	"github.com/miekg/dns"
)

func TestStopAllCleansDNSServerAndLateRequests(t *testing.T) {
	addr := fmt.Sprintf("127.0.0.1:%d", freePort(t))
	config := func(ip string) string {
		return fmt.Sprintf("hosts: {fixture.test: '%s'}\ndns: {enable: true, listen: '%s', use-hosts: true, default-nameserver: [127.0.0.1], nameserver: ['127.0.0.1:1']}", ip, addr)
	}
	mixed, ctrl, secret := startControlTestCore(t, config("192.0.2.1"))
	query := func(ip string) {
		t.Helper()
		for _, network := range []string{"udp", "tcp"} {
			client := &dns.Client{Net: network, Timeout: time.Second}
			msg := new(dns.Msg).SetQuestion("fixture.test.", dns.TypeA)
			reply, _, err := client.Exchange(msg, addr)
			if err != nil || len(reply.Answer) != 1 || reply.Answer[0].(*dns.A).A.String() != ip {
				t.Fatalf("DNS %s: expected %s, got %v (%v)", network, ip, reply, err)
			}
		}
	}
	query("192.0.2.1")
	before := currentController.runtime.dns
	raw := fmt.Sprintf("mixed-port: %d\n%s\nrules: ['MATCH,DIRECT']", mixed, config("192.0.2.2"))
	body, _ := json.Marshal(map[string]string{"payload": raw})
	if resp, data := controlRequest(t, http.MethodPut, "http://"+ctrl+"/configs", secret, body); resp.StatusCode != 204 {
		t.Fatalf("reload DNS: %d %s", resp.StatusCode, data)
	}
	if currentController.runtime.dns != before {
		t.Fatal("same-address reload replaced the DNS sockets")
	}
	query("192.0.2.2")
	StopAll()
	if err := probePort(addr, true); err != nil {
		t.Fatalf("DNS listener still bound after StopAll: %v", err)
	}
	req, _ := http.NewRequest(http.MethodGet, "http://"+ctrl+"/version", nil)
	req.Header.Set("Authorization", "Bearer "+secret)
	client := &http.Client{Timeout: time.Second}
	if resp, err := client.Do(req); err == nil {
		_ = resp.Body.Close()
		t.Fatal("controller accepted a request after StopAll")
	}
}

func TestReloadReusesPreviousDNSPortForProxy(t *testing.T) {
	dnsPort := freePort(t)
	addr := fmt.Sprintf("127.0.0.1:%d", dnsPort)
	_, ctrl, secret := startControlTestCore(t, fmt.Sprintf("dns: {enable: true, listen: '%s', default-nameserver: [127.0.0.1], nameserver: ['127.0.0.1:1']}", addr))
	raw := fmt.Sprintf("mixed-port: %d\ndns: {enable: false}\nrules: ['MATCH,DIRECT']", dnsPort)
	body, _ := json.Marshal(map[string]string{"payload": raw})
	if resp, data := controlRequest(t, http.MethodPut, "http://"+ctrl+"/configs", secret, body); resp.StatusCode != 204 {
		t.Fatalf("reload reusing old DNS port failed: %d %s", resp.StatusCode, data)
	}
	if currentController.runtime.dns != nil {
		t.Fatal("old DNS listener still active after disabling DNS")
	}
	if currentController.runtime.active.General.MixedPort != dnsPort {
		t.Fatalf("mixed-port = %d, want %d", currentController.runtime.active.General.MixedPort, dnsPort)
	}
}
