// SPDX-License-Identifier: GPL-3.0-or-later

package main

import (
	"context"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"tailscale.com/client/local"
	"tailscale.com/ipn"
	"tailscale.com/tsnet"
)

// The tailnet: the bridge is a Tailscale node of its own (tsnet, state in `tailnet/`), named
// lantern-<this Mac>, signed in from the Mac app's "Sign in with Tailscale". On it, the bridge
// serves devices the same API, with the same certificate and tokens, on the same port, so a
// device signed in to the same tailnet reaches this Mac away from home. It starts at launch when
// it has signed in before, else on login.
//
// While it's connected, a CONNECT proxy on 127.0.0.1 (a port and token of its own, per start,
// only in the admin status) lets the Mac app reach another Mac's bridge over the tailnet.
type tailnet struct {
	dir   string // <bridge>/tailnet
	name  func() string
	serve func(context.Context, net.Listener) error // the device API, on the tailnet's listener
	port  int
	life  context.Context

	mu      sync.Mutex
	srv     *tsnet.Server
	cancel  context.CancelFunc // ends this node's watch, listener and proxy
	state   string
	authURL string
	message string
	host    string // MagicDNS name, without the final dot
	ips     []string
	account string
	proxy   *tailnetProxy
	// StartLoginInteractive was called for this sign-in (watch): not again until it connects.
	loginAsked bool
}

// What the admin API says about the tailnet.
type tailnetStatus struct {
	State   string   `json:"state"` // signed_out, starting, needs_login, connected, failed
	AuthURL string   `json:"auth_url,omitempty"`
	Message string   `json:"message,omitempty"`
	Host    string   `json:"host,omitempty"`
	IPs     []string `json:"ips,omitempty"`
	Account string   `json:"account,omitempty"`
	Address string   `json:"address,omitempty"` // host:port, where devices reach the bridge
}

func newTailnet(dir string, port int, name func() string, serve func(context.Context, net.Listener) error) *tailnet {
	return &tailnet{dir: filepath.Join(dir, "tailnet"), port: port, name: name, serve: serve, state: "signed_out", life: context.Background()}
}

// resume starts the node at launch if it signed in before.
func (t *tailnet) resume(ctx context.Context) {
	t.mu.Lock()
	t.life = ctx
	t.mu.Unlock()
	if entries, err := os.ReadDir(t.dir); err == nil && len(entries) > 0 {
		if err := t.start(); err != nil {
			log.Printf("tailnet: %v", err)
		}
	}
}

func (t *tailnet) status() tailnetStatus {
	t.mu.Lock()
	defer t.mu.Unlock()
	s := tailnetStatus{State: t.state, AuthURL: t.authURL, Message: t.message, Host: t.host, IPs: t.ips, Account: t.account}
	if t.state == "connected" && t.host != "" {
		s.Address = net.JoinHostPort(t.host, fmt.Sprint(t.port))
	}
	return s
}

// hostname is the node's name on the tailnet: lantern-<this Mac's name, as a DNS label>.
func (t *tailnet) hostname() string {
	var sb strings.Builder
	for _, r := range strings.ToLower(t.name()) {
		switch {
		case r == '\'' || r == '’': // "Stephen’s Mac" → stephens-mac
		case r >= 'a' && r <= 'z', r >= '0' && r <= '9':
			sb.WriteRune(r)
		case sb.Len() > 0 && !strings.HasSuffix(sb.String(), "-"):
			sb.WriteByte('-')
		}
	}
	slug := strings.Trim(sb.String(), "-")
	if slug == "" {
		slug = "mac"
	}
	return strings.TrimSuffix(("lantern-" + slug)[:min(len(slug)+8, 63)], "-")
}

// start brings the node up (signing in, if it must, is what the watch reports).
func (t *tailnet) start() error {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.srv != nil {
		return nil
	}
	if err := os.MkdirAll(t.dir, 0o700); err != nil {
		return err
	}
	logs, _ := os.OpenFile(filepath.Join(filepath.Dir(t.dir), "tailnet.log"), os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	srv := &tsnet.Server{
		Dir:      t.dir,
		Hostname: t.hostname(),
		UserLogf: func(format string, args ...any) { log.Printf("tailnet: "+format, args...) },
		Logf: func(format string, args ...any) {
			if logs != nil {
				fmt.Fprintf(logs, time.Now().Format(time.TimeOnly)+" "+format+"\n", args...)
			}
		},
	}
	t.state, t.message, t.authURL = "starting", "", ""
	if err := srv.Start(); err != nil {
		t.state, t.message = "failed", err.Error()
		return err
	}
	ln, err := srv.Listen("tcp", fmt.Sprintf(":%d", t.port))
	if err != nil {
		srv.Close()
		t.state, t.message = "failed", err.Error()
		return err
	}
	ctx, cancel := context.WithCancel(t.life)
	t.srv, t.cancel = srv, cancel
	go func() {
		if err := t.serve(ctx, ln); err != nil && ctx.Err() == nil {
			log.Printf("tailnet: serving: %v", err)
		}
	}()
	go t.watch(ctx, srv)
	go func() {
		<-ctx.Done()
		srv.Close()
	}()
	return nil
}

// watch follows the node's state: a URL to sign in at, then connected (its name and addresses).
func (t *tailnet) watch(ctx context.Context, srv *tsnet.Server) {
	lc, err := srv.LocalClient()
	if err != nil {
		t.fail(err)
		return
	}
	w, err := lc.WatchIPNBus(ctx, ipn.NotifyInitialState)
	if err != nil {
		if ctx.Err() == nil {
			t.fail(err)
		}
		return
	}
	defer w.Close()
	for {
		n, err := w.Next()
		if err != nil {
			if ctx.Err() == nil {
				t.fail(err)
			}
			return
		}
		t.mu.Lock()
		if n.BrowseToURL != nil && *n.BrowseToURL != "" {
			t.authURL = *n.BrowseToURL
		}
		if n.ErrMessage != nil {
			t.message = *n.ErrMessage
		}
		state := n.State
		t.mu.Unlock()
		if state == nil {
			continue
		}
		switch *state {
		case ipn.NeedsLogin:
			t.set("needs_login")
			if st, err := lc.StatusWithoutPeers(ctx); err == nil && st.AuthURL != "" {
				t.mu.Lock()
				t.authURL = st.AuthURL
				t.mu.Unlock()
			}
			// Signed out while running (its key expired): tsnet only asks for a URL as it
			// starts, so ask for one now, once until it signs in again.
			t.mu.Lock()
			ask := t.authURL == "" && !t.loginAsked
			if ask {
				t.loginAsked = true
			}
			t.mu.Unlock()
			if ask {
				t.startLogin(ctx, lc)
			}
		case ipn.Running:
			st, err := lc.StatusWithoutPeers(ctx)
			if err != nil {
				continue
			}
			t.mu.Lock()
			t.state, t.authURL, t.message, t.loginAsked = "connected", "", "", false
			t.ips = nil
			if st.Self != nil {
				t.host = strings.TrimSuffix(st.Self.DNSName, ".")
				for _, ip := range st.Self.TailscaleIPs {
					if ip.Is4() { // what Lantern dials
						t.ips = append(t.ips, ip.String())
					}
				}
				if u, ok := st.User[st.Self.UserID]; ok {
					t.account = u.LoginName
				}
			}
			if t.proxy == nil {
				t.proxy = startProxy(ctx, srv)
			}
			t.mu.Unlock()
			log.Printf("tailnet: connected as %s", t.host)
		default:
			t.set("starting")
		}
	}
}

// startLogin asks the node for a URL to sign in at; it comes on the IPN bus (watch).
func (t *tailnet) startLogin(ctx context.Context, lc *local.Client) {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	if err := lc.StartLoginInteractive(ctx); err != nil {
		log.Printf("tailnet: start login: %v", err)
	}
}

func (t *tailnet) set(state string) {
	t.mu.Lock()
	t.state = state
	t.mu.Unlock()
}

func (t *tailnet) fail(err error) {
	log.Printf("tailnet: %v", err)
	t.mu.Lock()
	t.state, t.message = "failed", err.Error()
	t.mu.Unlock()
}

// login starts the node if it isn't running, and waits up to 15 s for the URL to sign in at
// (or for it to connect: a node that signed in before needs none).
func (t *tailnet) login(ctx context.Context) tailnetStatus {
	t.mu.Lock()
	failed := t.state == "failed"
	t.mu.Unlock()
	if failed {
		t.stop() // start again from its state
	}
	if err := t.start(); err != nil {
		return t.status()
	}
	// A node that needs to sign in but has no URL for it (its key expired while it ran): ask.
	t.mu.Lock()
	srv, needsURL := t.srv, t.state == "needs_login" && t.authURL == ""
	t.mu.Unlock()
	if needsURL && srv != nil {
		if lc, err := srv.LocalClient(); err == nil {
			t.startLogin(ctx, lc)
		}
	}
	deadline := time.After(15 * time.Second)
	for {
		s := t.status()
		if s.AuthURL != "" || s.State == "connected" || s.State == "failed" {
			return s
		}
		select {
		case <-ctx.Done():
			return s
		case <-deadline:
			return s
		case <-time.After(200 * time.Millisecond):
		}
	}
}

// logout signs the node out of the tailnet and forgets it: the folder goes.
func (t *tailnet) logout(ctx context.Context) error {
	t.mu.Lock()
	srv := t.srv
	t.mu.Unlock()
	if srv != nil {
		if lc, err := srv.LocalClient(); err == nil {
			ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
			if err := lc.Logout(ctx); err != nil {
				log.Printf("tailnet: logout: %v", err)
			}
			cancel()
		}
	}
	t.stop()
	return os.RemoveAll(t.dir)
}

func (t *tailnet) stop() {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.cancel != nil {
		t.cancel()
	}
	if t.srv != nil {
		t.srv.Close()
	}
	if t.proxy != nil {
		t.proxy.ln.Close()
	}
	t.srv, t.cancel, t.proxy, t.loginAsked = nil, nil, nil, false
	t.state, t.authURL, t.message, t.host, t.ips, t.account = "signed_out", "", "", "", nil, ""
}

// The proxy's port and token, for the Mac app (admin status only).
type proxyInfo struct {
	Port  int    `json:"port"`
	Token string `json:"token"`
}

func (t *tailnet) proxyInfo() *proxyInfo {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.proxy == nil || t.state != "connected" {
		return nil
	}
	return &proxyInfo{Port: t.proxy.ln.Addr().(*net.TCPAddr).Port, Token: t.proxy.token}
}

// address is where devices reach the bridge on a tailnet, or "": the bridge's own node when it's
// connected, else the Mac's Tailscale app's (systemTailnet).
func (t *tailnet) address(port int) string {
	if s := t.status(); s.Address != "" {
		return s.Address
	}
	if self := systemTailnet(); self.host != "" {
		return net.JoinHostPort(self.host, fmt.Sprint(port))
	}
	return ""
}

// What a pair response says about the tailnet: where this Mac is on it, for a device signed in
// to the same tailnet. A device signs itself in; there's no key to hand over.
type tailnetOffer struct {
	Status  string   `json:"status"` // "ok" or "not_configured"
	Message string   `json:"message,omitempty"`
	Host    string   `json:"host,omitempty"`
	IPs     []string `json:"ips,omitempty"`
	Address string   `json:"address,omitempty"` // host:port
}

func (t *tailnet) offer(port int) tailnetOffer {
	if s := t.status(); s.Address != "" {
		return tailnetOffer{Status: "ok", Host: s.Host, IPs: s.IPs, Address: s.Address}
	}
	if self := systemTailnet(); self.host != "" {
		return tailnetOffer{Status: "ok", Host: self.host, IPs: self.ips, Address: net.JoinHostPort(self.host, fmt.Sprint(port))}
	}
	return tailnetOffer{Status: "not_configured", Message: "The Mac isn't signed in to Tailscale: this device reaches it on the home network only."}
}

type tailnetIdentity struct {
	host string
	ips  []string
}

// systemTailnet is this Mac on its tailnet by the Tailscale app or CLI (MagicDNS name and
// addresses); empty without Tailscale. Asked at most every 30 s (the catalog is polled).
// LANTERN_TAILNET_HOST stands in for it (checks on a Mac without it).
func systemTailnet() tailnetIdentity {
	if h := os.Getenv("LANTERN_TAILNET_HOST"); h != "" {
		return tailnetIdentity{host: h}
	}
	systemCache.mu.Lock()
	defer systemCache.mu.Unlock()
	if time.Since(systemCache.at) > 30*time.Second {
		systemCache.id, systemCache.at = askTailscaleApp(), time.Now()
	}
	return systemCache.id
}

var systemCache struct {
	mu sync.Mutex
	at time.Time
	id tailnetIdentity
}

func askTailscaleApp() tailnetIdentity {
	for _, ts := range []string{"/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"} {
		if _, err := os.Stat(ts); err != nil {
			continue
		}
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		out, err := exec.CommandContext(ctx, ts, "status", "--json").Output()
		cancel()
		if err != nil {
			continue
		}
		var status struct {
			BackendState string `json:"BackendState"`
			Self         struct {
				DNSName      string   `json:"DNSName"`
				TailscaleIPs []string `json:"TailscaleIPs"`
			} `json:"Self"`
		}
		if json.Unmarshal(out, &status) != nil || status.BackendState != "Running" {
			continue
		}
		var ips []string
		for _, ip := range status.Self.TailscaleIPs {
			if !strings.Contains(ip, ":") { // IPv4 only: what Lantern dials
				ips = append(ips, ip)
			}
		}
		return tailnetIdentity{host: strings.TrimSuffix(status.Self.DNSName, "."), ips: ips}
	}
	return tailnetIdentity{}
}

// tailnetProxy: CONNECT only, to anything on the tailnet, for whoever has the token
// (`Proxy-Authorization: Basic base64("lantern:<token>")`).
type tailnetProxy struct {
	ln    net.Listener
	token string
}

func startProxy(ctx context.Context, srv *tsnet.Server) *tailnetProxy {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		log.Printf("tailnet: proxy: %v", err)
		return nil
	}
	p := &tailnetProxy{ln: ln, token: randomString(24)}
	want := "Basic " + base64.StdEncoding.EncodeToString([]byte("lantern:"+p.token))
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodConnect {
			http.Error(w, "CONNECT only", http.StatusMethodNotAllowed)
			return
		}
		if subtle.ConstantTimeCompare([]byte(r.Header.Get("Proxy-Authorization")), []byte(want)) != 1 {
			w.Header().Set("Proxy-Authenticate", `Basic realm="lantern"`)
			http.Error(w, "", http.StatusProxyAuthRequired)
			return
		}
		dial, cancel := context.WithTimeout(r.Context(), 15*time.Second)
		upstream, err := srv.Dial(dial, "tcp", r.Host)
		cancel()
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		conn, buf, err := http.NewResponseController(w).Hijack()
		if err != nil {
			upstream.Close()
			return
		}
		_, _ = conn.Write([]byte("HTTP/1.1 200 Connection Established\r\n\r\n"))
		go func() {
			_, _ = io.Copy(upstream, buf) // what the client sent after the request, then the rest
			upstream.Close()
		}()
		_, _ = io.Copy(conn, upstream)
		conn.Close()
	})
	server := &http.Server{Handler: handler, ReadHeaderTimeout: 10 * time.Second}
	go func() {
		<-ctx.Done()
		server.Close()
	}()
	go func() {
		if err := server.Serve(ln); err != nil && !errors.Is(err, http.ErrServerClosed) {
			log.Printf("tailnet: proxy: %v", err)
		}
	}()
	return p
}
