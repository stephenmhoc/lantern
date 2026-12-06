// SPDX-License-Identifier: GPL-3.0-or-later

package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

// Splash serves the model: one `splash serve` the bridge starts, keeps running, switches to
// another model when asked, and stops with it. Everything the bridge asks of it is here; the
// models it can serve are in catalog.go, downloads in download.go, installing it in install.go.
const (
	splashMinVersion  = "1.7.3"
	defaultSplashPort = 11480
)

// Splash's exit status when it gives up (a model it can't fetch, not enough memory): retrying at
// once won't help, so the bridge waits longest before trying again.
const splashGaveUp = 69

// How long a Splash asked to stop (SIGINT) has before it's killed: longer than the 15 s Splash
// itself gives its engine after SIGTERM, so it can stop its engine itself.
const splashStopGrace = 20 * time.Second

type splashState string

const (
	splashMissing    splashState = "missing"    // not installed
	splashOutdated   splashState = "outdated"   // older than splashMinVersion
	splashInstalling splashState = "installing" // Homebrew at work (install.go)
	splashIdle       splashState = "idle"       // installed, nothing to serve
	splashStarting   splashState = "starting"
	splashReady      splashState = "ready"
	splashFailed     splashState = "failed"
)

// What the admin API says about Splash.
type splashStatus struct {
	State    splashState   `json:"state"`
	Message  string        `json:"message,omitempty"` // why it failed, or what it's doing
	Version  string        `json:"version,omitempty"`
	URL      string        `json:"url"`
	Model    string        `json:"model"`   // the current model's id; "" when it serves none
	Adopted  bool          `json:"adopted"` // a server the bridge didn't start (LANTERN_BRIDGE_UPSTREAM)
	Restarts int           `json:"restarts"`
	Since    time.Time     `json:"since"`
	Drafter  *drafterStats `json:"drafter,omitempty"`
}

// The drafter's work on the last reply, from the stream's final chunk (`timings`, and
// `metrics.speculation` when Splash reports it).
type drafterStats struct {
	Drafted       int       `json:"draft_n"`
	Accepted      int       `json:"draft_n_accepted"`
	AcceptRate    float64   `json:"accept_rate"`
	Cycles        int       `json:"cycles,omitempty"`
	TokensPerStep float64   `json:"tokens_per_step,omitempty"`
	TokensPerSec  float64   `json:"tokens_per_second,omitempty"`
	At            time.Time `json:"at"`
}

type splash struct {
	url     string // http://127.0.0.1:<port>
	port    int
	adopted bool
	dir     string             // the bridge's folder: splash.pid, splash.log, install.log
	save    func(string) error // keeps the current model in settings.json
	wake    chan struct{}      // the run loop looks again: a switch, a download, an install

	knowledge knowledgeCache
	downloads downloads

	mu          sync.Mutex
	status      splashStatus
	life        context.Context    // the run loop's: downloads and installs end with it
	bin         string             // `splash`, once found
	libexec     string             // its installer's folder; "" when it isn't where it should be
	cancelServe context.CancelFunc // stops the Splash serving now, to switch or install
	serving     string             // the model that Splash is (being) started with, while cancelServe is set
	served      []model            // what the Splash serving now lists, once ready
	unsupported map[string]string  // "<version> <model id>" → why that Splash can't serve it
	installing  bool
	installErr  string // how the last install failed, until one works
	// A Splash being stopped (a switch, Stop Serving, an install, or one left running), and its
	// model when known: the catalog says "Unloading Inkling 2 Mini…" until it has exited.
	unloading      bool
	unloadingModel string
	// A download whose installer loads a model (download.go) pauses serving until it's done, so
	// two models are never in memory at once: its id while it does.
	pausedFor string
	// Models to download once the install running now is done (a download asked for with
	// update_splash: install.go), in the order asked.
	afterInstall []string
	client       *http.Client
}

func newSplash(dir string, port int, upstream, model string, save func(string) error) *splash {
	s := &splash{dir: dir, port: port, url: fmt.Sprintf("http://127.0.0.1:%d", port), save: save,
		wake: make(chan struct{}, 1), unsupported: map[string]string{}, life: context.Background(),
		client: &http.Client{Timeout: 3 * time.Second}}
	if upstream != "" {
		s.url, s.adopted, model = strings.TrimRight(upstream, "/"), true, ""
	}
	s.status = splashStatus{State: splashStarting, URL: s.url, Model: model, Adopted: s.adopted, Since: time.Now()}
	return s
}

func (s *splash) snapshot() splashStatus {
	s.mu.Lock()
	defer s.mu.Unlock()
	st := s.status
	if st.Drafter != nil {
		d := *st.Drafter
		st.Drafter = &d
	}
	if st.Message == "" && s.installErr != "" {
		st.Message = s.installErr // left until an install works
	}
	return st
}

// installError is how the last install failed, until one works.
func (s *splash) installError() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.installErr
}

func (s *splash) set(state splashState, message string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.setLocked(state, message)
}

func (s *splash) setLocked(state splashState, message string) {
	if s.installing && state != splashInstalling {
		return // install.go says what's happening until it's done
	}
	if s.status.State != state || s.status.Message != message {
		log.Printf("splash: %s %s", state, message)
		s.status.Since = time.Now()
	}
	s.status.State, s.status.Message = state, message
	if state != splashReady {
		s.served = nil
	}
}

// poke wakes the run loop.
func (s *splash) poke() {
	select {
	case s.wake <- struct{}{}:
	default:
	}
}

func (s *splash) servedModels() []model {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.served
}

// ready says whether chats can go to Splash now, and if not, why, for people.
func (s *splash) ready() (bool, string) {
	st := s.snapshot()
	switch st.State {
	case splashReady:
		return true, ""
	case splashStarting:
		if st.Model == "" {
			return false, "Splash is starting."
		}
		return false, displayName(st.Model) + " is starting."
	case splashInstalling:
		return false, "Splash is being installed."
	default:
		return false, st.Message
	}
}

// switchTo makes id the current model ("" for none), kept in settings.json, and stops the Splash
// serving another. The run loop then starts it straight away. The caller checked that id can be
// served.
func (s *splash) switchTo(id string) error {
	s.mu.Lock()
	defer s.poke()
	defer s.mu.Unlock()
	if s.cancelServe != nil && s.serving != id {
		s.stopServingLocked() // whatever was stored, the Splash running serves another
	}
	if s.status.Model == id {
		return nil // the run loop looks again: one that failed tries now
	}
	if err := s.save(id); err != nil {
		return err
	}
	log.Printf("splash: switching to %q", id)
	s.status.Model = id
	if id == "" {
		s.setLocked(splashIdle, "")
	} else if s.status.State == splashReady || s.status.State == splashStarting || s.status.State == splashFailed || s.status.State == splashIdle {
		s.setLocked(splashStarting, "")
	}
	return nil
}

// stopServingLocked stops the Splash serving: the run loop's serveOnce stops it, all of it, and
// returns. Until then the catalog says it's unloading.
func (s *splash) stopServingLocked() {
	if s.cancelServe == nil {
		return
	}
	s.unloading, s.unloadingModel = true, s.serving
	s.cancelServe()
}

// locate finds `splash` (LANTERN_SPLASH_BIN, else the PATH and where Homebrew puts it), its
// version, and its installer: <the binary's real folder>/../libexec.
func (s *splash) locate() error {
	bin, v, err := findSplash()
	libexec := ""
	if bin != "" {
		if real, err := filepath.EvalSymlinks(bin); err == nil {
			dir := filepath.Join(filepath.Dir(real), "..", "libexec")
			if isFile(filepath.Join(dir, "install", "models.py")) && isFile(filepath.Join(dir, "python", "bin", "python3")) {
				libexec = filepath.Clean(dir)
			}
		}
	}
	s.mu.Lock()
	s.bin, s.libexec, s.status.Version = bin, libexec, v
	s.mu.Unlock()
	return err
}

func isFile(path string) bool {
	info, err := os.Stat(path)
	return err == nil && !info.IsDir()
}

func (s *splash) where() (bin, libexec, version string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.bin, s.libexec, s.status.Version
}

// fitsMemory says whether this Mac has the memory m needs, and if not, says so: no Splash fixes it.
func fitsMemory(m catalogModel) (bool, string) {
	if m.MinMemory > 0 && memoryGB() > 0 && memoryGB() < m.MinMemory {
		return false, fmt.Sprintf("Needs a Mac with %d GB of memory (this one has %d GB).", m.MinMemory, memoryGB())
	}
	return true, ""
}

// supported says whether this Splash can serve m on this Mac, and if not, why. Unless it's the
// memory (fitsMemory), a newer Splash fixes it.
func (s *splash) supported(m catalogModel) (bool, string) {
	if ok, why := fitsMemory(m); !ok {
		return false, why
	}
	bin, libexec, v := s.where()
	if bin == "" || v == "" {
		return true, "" // no Splash to ask yet
	}
	if m.MinSplash != "" && !versionAtLeast(v, m.MinSplash) {
		return false, "Needs Splash " + m.MinSplash + " or later: update Splash."
	}
	if libexec != "" && !strings.Contains(s.knowledge.get(libexec, v).families, m.Marker) {
		return false, "Needs a newer Splash: update Splash."
	}
	s.mu.Lock()
	why, no := s.unsupported[v+" "+m.ID]
	s.mu.Unlock()
	return !no, why
}

// installed says whether m is downloaded: its installation's model.json, where Splash's installer
// says it is. Without the installer, Splash downloads what it needs as it starts, as before
// 2.1, so every model counts as installed.
func (s *splash) installed(m catalogModel) bool {
	bin, libexec, v := s.where()
	if bin == "" {
		return false
	}
	if libexec == "" {
		return true
	}
	path := s.knowledge.link(libexec, v, m)
	return path != "" && isFile(filepath.Join(path, "model.json"))
}

// downloaded says whether Splash's installer has m, whatever this Mac can serve.
func (s *splash) downloaded(m catalogModel) bool {
	_, libexec, _ := s.where()
	return libexec != "" && s.installed(m)
}

func (s *splash) downloadSize(m catalogModel) int64 {
	_, libexec, v := s.where()
	if libexec == "" {
		return 0
	}
	return s.knowledge.get(libexec, v).sizes[m.ID]
}

// noteUnsupported remembers a model this Splash turned down for its family, so the catalog says
// so until Splash is updated.
func (s *splash) noteUnsupported(id, message string) {
	if !strings.Contains(message, "no DFlash2 draft is known") {
		return
	}
	_, _, v := s.where()
	s.mu.Lock()
	s.unsupported[v+" "+id] = "Needs a newer Splash: update Splash."
	s.mu.Unlock()
}

// run keeps the current model served until ctx ends, then stops Splash. An adopted server is
// only watched.
func (s *splash) run(ctx context.Context) {
	s.mu.Lock()
	s.life = ctx
	s.mu.Unlock()
	if s.adopted {
		s.watchAdopted(ctx)
		return
	}
	// A Splash left on this port (a bridge that died, or the one this replaces) goes first, even
	// when this bridge has nothing to serve: it holds a model's memory.
	s.clearLeftovers()
	backoff := 2 * time.Second
	for ctx.Err() == nil {
		var wait time.Duration // 0: until something changes
		s.mu.Lock()
		installing, paused := s.installing, s.pausedFor
		s.mu.Unlock()
		err := s.locate()
		bin, _, _ := s.where()
		current := catalogEntry(s.snapshot().Model)
		switch {
		case installing:
			// install.go says what it's doing, and wakes the loop when done.
		case bin == "" && err != nil:
			s.set(splashMissing, "Splash isn't installed.")
			wait = 30 * time.Second // someone may install it by hand
		case err != nil:
			s.set(splashOutdated, err.Error())
			wait = time.Minute
		case current == nil:
			s.set(splashIdle, "")
		default:
			if ok, why := s.supported(*current); !ok {
				s.set(splashIdle, current.Name+": "+why)
				break
			}
			if !s.installed(*current) {
				s.set(splashIdle, current.Name+" isn't downloaded.")
				break
			}
			if paused != "" {
				s.set(splashIdle, current.Name+" is paused while "+displayName(paused)+" is prepared.")
				break
			}
			serveCtx, cancel := context.WithCancel(ctx)
			s.mu.Lock()
			// A switch, Stop Serving or an install since current was read had no Splash to
			// cancel: look again rather than start the old model.
			stale := s.installing || s.pausedFor != "" || s.status.Model != current.ID
			if !stale {
				s.cancelServe, s.serving = cancel, current.ID
			}
			s.mu.Unlock()
			if stale {
				cancel()
				continue
			}
			started := time.Now()
			code, message := s.serveOnce(serveCtx, bin, *current)
			stopped := serveCtx.Err() != nil
			cancel()
			s.mu.Lock()
			s.cancelServe, s.serving = nil, ""
			s.unloading, s.unloadingModel = false, "" // all of it has exited
			s.mu.Unlock()
			if ctx.Err() != nil {
				return
			}
			if stopped {
				backoff = 2 * time.Second
				continue // switched, or stopped for an install: straight on
			}
			s.noteUnsupported(current.ID, message)
			if time.Since(started) > 5*time.Minute {
				backoff = 2 * time.Second // it ran fine for a while: this is a new problem
			}
			if code == splashGaveUp {
				backoff = 5 * time.Minute
			}
			s.set(splashFailed, message)
			s.mu.Lock()
			s.status.Restarts++
			s.mu.Unlock()
			wait = backoff
			backoff = min(backoff*2, 5*time.Minute)
		}
		var timer <-chan time.Time
		if wait > 0 {
			timer = time.After(wait)
		}
		select {
		case <-ctx.Done():
			return
		case <-s.wake:
			backoff = 2 * time.Second
		case <-timer:
		}
	}
}

// serveOnce runs one `splash serve` of m until it exits or ctx ends, and says why it stopped.
//
// It's the only place Splash starts, called only from the run loop, so two never overlap: any
// Splash left on the port is stopped first, and it returns only once the whole tree it started
// (the launcher, its engine, anything else in its process group) has exited.
func (s *splash) serveOnce(ctx context.Context, bin string, m catalogModel) (int, string) {
	s.clearLeftovers()
	if ctx.Err() != nil {
		return 0, "" // switched or stopped while the last one stopped
	}
	s.mu.Lock()
	offline := s.libexec != "" // the installer says it's installed: never ask the Hub
	if s.status.Model == m.ID {
		s.setLocked(splashStarting, "")
	}
	s.mu.Unlock()
	logFile, err := os.OpenFile(filepath.Join(s.dir, "splash.log"), os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return 1, err.Error()
	}
	defer logFile.Close()
	tail := &lastLines{max: 30}
	args := splashArgs(s.port, m, offline)
	cmd := exec.Command(bin, args...)
	cmd.Stdout = io.MultiWriter(logFile, tail)
	cmd.Stderr = cmd.Stdout
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true} // a group of its own: its engine stops with it
	// Splash stops itself when this process ends (as it does for its own app), so a bridge that
	// dies without stopping it (SIGKILL, a crash) doesn't leave a model in memory.
	cmd.Env = append(os.Environ(), "SPLASH_APP_PID="+strconv.Itoa(os.Getpid()))
	if err := cmd.Start(); err != nil {
		return 1, "Splash didn't start: " + err.Error()
	}
	pid := cmd.Process.Pid
	s.writePidRecord(pid, m.ID)
	defer s.removePidRecord(pid)
	log.Printf("splash: started %s %s (pid %d)", bin, strings.Join(args, " "), pid)

	exited := make(chan error, 1)
	go func() { exited <- cmd.Wait() }()
	ready := time.NewTicker(time.Second)
	defer ready.Stop()
	for tick := 0; ; tick++ {
		select {
		case err := <-exited:
			// The launcher has gone; anything it left (its engine) goes too, before a restart.
			stopTree([]int{pid}, []int{pid}, splashStopGrace)
			code := cmd.ProcessState.ExitCode()
			message := tail.reason()
			if message == "" && err != nil {
				message = err.Error()
			}
			if message == "" {
				message = fmt.Sprintf("Splash stopped (exit %d).", code)
			}
			return code, message
		case <-ready.C:
			if st := s.snapshot(); st.State != splashReady && ctx.Err() == nil && s.probe(ctx) {
				s.becameReady(ctx, m.ID)
				s.writePidRecord(pid, m.ID) // its engine is running by now
			} else if tick%5 == 0 {
				s.writePidRecord(pid, m.ID)
			}
		case <-ctx.Done():
			// As Ctrl+C would; then for good if it hasn't stopped in time. Done only when the
			// whole tree has exited and its memory is free.
			s.setUnloading(m.ID, true)
			stopTree([]int{pid}, []int{pid}, splashStopGrace)
			<-exited
			s.setUnloading("", false)
			log.Printf("splash: stopped %s", m.ID)
			return 0, ""
		}
	}
}

// becameReady notes that Splash serves id (unless the current model changed meanwhile) and
// what it lists, which the catalog shows without asking Splash each time.
func (s *splash) becameReady(ctx context.Context, id string) {
	models, err := s.listModels(ctx)
	s.mu.Lock()
	defer s.mu.Unlock()
	if (id != "" && s.status.Model != id) || ctx.Err() != nil {
		return
	}
	s.setLocked(splashReady, "")
	if err == nil {
		s.served = models
	}
}

func (s *splash) watchAdopted(ctx context.Context) {
	_ = s.locate() // only for its version
	for ctx.Err() == nil {
		if s.probe(ctx) {
			s.becameReady(ctx, "")
		} else {
			s.set(splashFailed, "Splash isn't answering at "+s.url+".")
		}
		select {
		case <-ctx.Done():
		case <-time.After(5 * time.Second):
		}
	}
}

func (s *splash) probe(ctx context.Context) bool {
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, s.url+"/ready", nil)
	resp, err := s.client.Do(req)
	if err != nil {
		return false
	}
	defer resp.Body.Close()
	var body struct{ Status string }
	_ = json.NewDecoder(io.LimitReader(resp.Body, 4096)).Decode(&body)
	return resp.StatusCode == http.StatusOK && body.Status == "ready"
}

// listModels asks Splash for its models, as devices see them.
func (s *splash) listModels(ctx context.Context) ([]model, error) {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, s.url+"/v1/models", nil)
	resp, err := s.client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	var listing struct {
		Data []struct {
			ID        string `json:"id"`
			Context   int    `json:"context_length"`
			Vision    bool   `json:"vision"`
			Reasoning *struct {
				Thinks  bool     `json:"thinks"`
				Efforts []string `json:"efforts"`
				Default string   `json:"default"`
			} `json:"reasoning"`
		} `json:"data"`
	}
	if resp.StatusCode != http.StatusOK {
		return nil, errors.New(resp.Status)
	}
	if err := json.NewDecoder(resp.Body).Decode(&listing); err != nil {
		return nil, err
	}
	out := []model{}
	for _, m := range listing.Data {
		info := modelInfo{Backend: "splash", BackendName: "Splash", Name: m.ID, Vision: m.Vision, Tools: true, Context: m.Context}
		if r := m.Reasoning; r != nil {
			info.Thinking, info.Efforts, info.DefaultEffort = r.Thinks, r.Efforts, r.Default
		}
		out = append(out, model{ID: m.ID, Object: "model", OwnedBy: "splash", Lantern: info})
	}
	return out, nil
}

// noteTimings keeps the drafter's numbers from a reply's final chunk.
func (s *splash) noteTimings(chunk []byte) {
	var c struct {
		Timings *struct {
			DraftN          int     `json:"draft_n"`
			DraftAccepted   int     `json:"draft_n_accepted"`
			PredictedPerSec float64 `json:"predicted_per_second"`
		} `json:"timings"`
		Metrics *struct {
			Speculation *struct {
				Drafted  int `json:"drafted_tokens"`
				Accepted int `json:"accepted_draft_tokens"`
				Cycles   int `json:"cycles"`
			} `json:"speculation"`
		} `json:"metrics"`
	}
	if json.Unmarshal(chunk, &c) != nil {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	d := s.status.Drafter
	if d == nil || time.Since(d.At) > time.Minute {
		d = &drafterStats{}
	}
	if t := c.Timings; t != nil {
		*d = drafterStats{Drafted: t.DraftN, Accepted: t.DraftAccepted, TokensPerSec: t.PredictedPerSec}
	}
	if c.Metrics != nil && c.Metrics.Speculation != nil {
		sp := c.Metrics.Speculation
		if c.Timings == nil {
			d.Drafted, d.Accepted = sp.Drafted, sp.Accepted
		}
		d.Cycles = sp.Cycles
		if sp.Cycles > 0 {
			d.TokensPerStep = float64(sp.Accepted+sp.Cycles) / float64(sp.Cycles) // each step: what it accepted, then the model's own token
		}
	}
	if d.Drafted > 0 {
		d.AcceptRate = float64(d.Accepted) / float64(d.Drafted)
	}
	d.At = time.Now()
	s.status.Drafter = d
}

// findSplash finds `splash`: LANTERN_SPLASH_BIN alone when set (the e2e's stand-in), else on the
// PATH or where Homebrew puts it. Found but too old, it says so with the version.
func findSplash() (string, string, error) {
	dirs := append(filepath.SplitList(os.Getenv("PATH")), "/opt/homebrew/bin", "/usr/local/bin")
	paths := []string{}
	for _, dir := range dirs {
		paths = append(paths, filepath.Join(dir, "splash"))
	}
	if p := os.Getenv("LANTERN_SPLASH_BIN"); p != "" {
		paths = []string{p}
	}
	var tooOld error
	var oldBin, oldVersion string
	for _, path := range paths {
		if !isFile(path) {
			continue
		}
		v, err := splashVersion(path)
		if err == nil {
			return path, v, nil
		}
		tooOld, oldBin, oldVersion = err, path, v
	}
	if tooOld != nil {
		return oldBin, oldVersion, tooOld
	}
	return "", "", errors.New("Splash isn't installed.")
}

func splashVersion(path string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, path, "--version").CombinedOutput()
	if err != nil {
		return "", fmt.Errorf("Splash at %s didn't run: %v", path, err)
	}
	v := strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(string(out)), "Splash"))
	if !versionAtLeast(v, splashMinVersion) {
		return v, fmt.Errorf("Splash %s is too old (%s or later needed): update Splash.", v, splashMinVersion)
	}
	return v, nil
}

func versionAtLeast(v, want string) bool {
	a, b := strings.Split(v, "."), strings.Split(want, ".")
	for i := range b {
		var x, y int
		if i < len(a) {
			x, _ = strconv.Atoi(strings.TrimLeftFunc(a[i], func(r rune) bool { return r < '0' || r > '9' }))
		}
		y, _ = strconv.Atoi(b[i])
		if x != y {
			return x > y
		}
	}
	return true
}

// lastLines keeps the end of Splash's output, to say why it stopped.
type lastLines struct {
	mu      sync.Mutex
	max     int
	lines   []string
	partial string
	onLine  func(string) // each line as it comes, if set
}

func (l *lastLines) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	text := l.partial + string(p)
	l.partial = ""
	sc := bufio.NewScanner(strings.NewReader(text))
	sc.Buffer(make([]byte, 0, 64<<10), 1<<20)
	complete := strings.HasSuffix(text, "\n")
	var got []string
	for sc.Scan() {
		got = append(got, sc.Text())
	}
	if !complete && len(got) > 0 {
		l.partial, got = got[len(got)-1], got[:len(got)-1]
	}
	for _, line := range got {
		if line = strings.TrimSpace(line); line != "" {
			l.lines = append(l.lines, line)
			if l.onLine != nil {
				l.onLine(line)
			}
		}
	}
	if len(l.lines) > l.max {
		l.lines = l.lines[len(l.lines)-l.max:]
	}
	return len(p), nil
}

// reason is Splash's last `error:` line, or else its last line.
func (l *lastLines) reason() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	lines := l.lines
	if l.partial != "" {
		lines = append(lines, l.partial)
	}
	for i := len(lines) - 1; i >= 0; i-- {
		if rest, ok := strings.CutPrefix(lines[i], "error:"); ok {
			return "Splash: " + strings.TrimSpace(rest)
		}
	}
	if len(lines) > 0 {
		return "Splash: " + lines[len(lines)-1]
	}
	return ""
}

// last is the last line starting with prefix, or "".
func (l *lastLines) last(prefix string) string {
	l.mu.Lock()
	defer l.mu.Unlock()
	for i := len(l.lines) - 1; i >= 0; i-- {
		if strings.HasPrefix(l.lines[i], prefix) {
			return l.lines[i]
		}
	}
	return ""
}
