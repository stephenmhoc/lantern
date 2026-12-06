// SPDX-License-Identifier: GPL-3.0-or-later

package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"syscall"
	"time"
)

// The library: a folder of ZIM files (Wikipedia, Stack Overflow… from Kiwix) that the models on
// this Mac, and the devices paired with it, can search. The bridge runs `lantern-zim` (ZimKit's
// helper over libzim, bundled beside it in Contents/MacOS) as a child over stdio (mcp.go) and
// puts the device API in front of it (libraryapi.go). Neither ever writes to the folder.
//
// The helper does the reading: it lists the folder (`open`, which keeps archives already open,
// and leaves a file changed in the last minute waiting), keeps one edition per Name (the newest
// Date; on a tie the smaller file), orders the sources (fewest pages first), searches and reads.
//
// It runs on demand, so no archive stays open and the drive can be ejected: started for a search
// or a read, for the first look at a folder (the bridge started, a folder chosen, Restart) and
// when the folder is seen to have changed; stopped after 3 idle minutes. While it's stopped the
// library object stays as it was (ready, with the last sources), and the folder is only stat'ed
// and listed by the bridge (no ZIM opened), at most once a minute and only when someone asks for
// the library object: nothing runs on a timer while nobody asks. A helper that exits, or says
// nothing for 60 s with answers owed (mcp.go), is started again 2 s after, doubling to 5 min,
// back to 2 s after a good run of 5 min.

type libraryState string

const (
	libNone          libraryState = "none" // no folder chosen
	libFolderMissing libraryState = "folder_missing"
	libNoAccess      libraryState = "no_access"
	libEmpty         libraryState = "empty"
	libStarting      libraryState = "starting"
	libFailed        libraryState = "failed"
	libReady         libraryState = "ready"
)

// The library as devices and the Mac app see it (README: "The library"). Devices never get a
// path: Folder is the folder's name; the admin API adds Path and each source's File.
type libraryStatus struct {
	State   libraryState    `json:"state"`
	Message string          `json:"message"`
	Folder  string          `json:"folder"`
	Path    string          `json:"path,omitempty"`
	Server  string          `json:"server"`  // the helper's version, once it has answered
	Waiting int             `json:"waiting"` // files not opened yet: still being copied
	Sources []librarySource `json:"sources"`
}

// One archive in the folder, in search order, as the helper's `open` gives it.
type librarySource struct {
	ID          string `json:"id"` // its Name ("wikipedia_en_all"): ids survive a newer edition
	Title       string `json:"title"`
	Description string `json:"description,omitempty"`
	Language    string `json:"language,omitempty"`
	Pages       int64  `json:"pages"`
	Bytes       int64  `json:"bytes"`
	Date        string `json:"date,omitempty"`
	Search      string `json:"search"`   // "full", "titles" (no full-text index) or "none" (unreadable)
	Searched    bool   `json:"searched"` // false for an older edition, or one that can't be read
	Duplicate   bool   `json:"duplicate,omitempty"`
	Error       string `json:"error,omitempty"` // why it can't be read
	File        string `json:"file,omitempty"`  // admin only: the file's name in the folder
}

// The helper's protocol version this bridge speaks (Packages/ZimKit/README.md).
const zimProtocol = 1

// The helper's error codes the bridge acts on.
const (
	zimFolderMissing = -32001
	zimNoAccess      = -32002
	zimNotOpen       = -32003
	zimNotFound      = -32004
	zimNotText       = -32005
)

type library struct {
	logDir    string // the bridge's folder: library.log
	save      func(string) error
	wake      chan struct{}
	silence   time.Duration // how long the helper may say nothing with answers owed
	idle      time.Duration // how long the helper runs with nothing asked of it
	lookEvery time.Duration // how often, at most, the folder is looked at while the helper is stopped

	mu            sync.Mutex
	folder        string
	state         libraryState
	message       string
	sources       []librarySource
	waiting       int        // files the last open left waiting (still being copied)
	seen          folderSig  // the folder as the bridge listed it before the last good open
	client        *mcpClient // the helper, once it has opened the folder; nil while stopped
	changed       chan struct{}
	serverVersion string
	needOpen      bool      // the folder must be opened (again) by the helper
	wanted        bool      // a search or read waits for the helper
	inflight      int       // searches and reads running
	lastUse       time.Time // the last search, read or open asked for
	lastLook      time.Time
	lookNow       bool
	restartNow    bool
	resetBackoff  bool
}

func newLibrary(bridgeDir, folder string, save func(string) error) *library {
	l := &library{logDir: bridgeDir, save: save, folder: folder, wake: make(chan struct{}, 1),
		silence: 60 * time.Second, idle: 3 * time.Minute, lookEvery: time.Minute,
		state: libNone, changed: make(chan struct{})}
	// The e2e: a hung helper found, an idle one stopped, a folder looked at, in seconds.
	for env, d := range map[string]*time.Duration{"LANTERN_LIBRARY_SILENCE": &l.silence, "LANTERN_LIBRARY_IDLE": &l.idle, "LANTERN_LIBRARY_LOOK": &l.lookEvery} {
		if v, err := time.ParseDuration(os.Getenv(env)); err == nil && v > 0 {
			*d = v
		}
	}
	if folder != "" {
		l.state, l.needOpen = libStarting, true
	}
	return l
}

// zimBinary is the helper: LANTERN_ZIM_BIN (development, the e2e), else lantern-zim beside the
// bridge (Contents/MacOS in the app).
func zimBinary() string {
	if p := os.Getenv("LANTERN_ZIM_BIN"); p != "" {
		return p
	}
	exe, err := os.Executable()
	if err != nil {
		return ""
	}
	if real, err := filepath.EvalSymlinks(exe); err == nil {
		exe = real
	}
	return filepath.Join(filepath.Dir(exe), "lantern-zim")
}

func (l *library) poke() {
	select {
	case l.wake <- struct{}{}:
	default:
	}
}

// changedLocked wakes whoever waits for the helper (acquire). Call with mu held.
func (l *library) changedLocked() {
	close(l.changed)
	l.changed = make(chan struct{})
}

func (l *library) set(state libraryState, message string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.setLocked(state, message)
}

func (l *library) setLocked(state libraryState, message string) {
	message, _, _ = strings.Cut(strings.TrimSpace(message), "\n") // libzim's are several lines
	if l.state != state || l.message != message {
		log.Printf("library: %s %s", state, message)
	}
	l.state, l.message = state, message
	l.changedLocked()
}

// snapshot is the library object; admin adds the paths. Asking for it is what keeps it current:
// at most every minute, while the helper is stopped, the bridge looks at the folder (a stat and
// a listing, no ZIM opened), so the page follows a drive unplugged or a file added.
func (l *library) snapshot(admin bool) libraryStatus {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.folder != "" && time.Since(l.lastLook) >= l.lookEvery {
		l.lastLook, l.lookNow = time.Now(), true
		l.poke()
	}
	s := libraryStatus{State: l.state, Message: l.message, Server: l.serverVersion, Waiting: l.waiting, Sources: []librarySource{}}
	if l.folder != "" {
		s.Folder = filepath.Base(l.folder)
	}
	if admin {
		s.Path = l.folder
	}
	for _, src := range l.sources {
		if !admin {
			src.File = ""
		}
		s.Sources = append(s.Sources, src)
	}
	return s
}

// setFolder keeps the folder (the Mac app's Choose Folder…) and starts on it; "" forgets it.
func (l *library) setFolder(path string) error {
	if path != "" {
		path = filepath.Clean(path)
		if !filepath.IsAbs(path) {
			return errors.New("The folder's path must be absolute.")
		}
		info, err := os.Stat(path)
		switch {
		case errors.Is(err, fs.ErrPermission):
			// Not readable by the bridge (yet): kept, and shown as no_access.
		case err != nil:
			return fmt.Errorf("There's no folder at %s.", path)
		case !info.IsDir():
			return fmt.Errorf("%s isn't a folder.", path)
		}
	}
	if err := l.save(path); err != nil {
		return err
	}
	l.mu.Lock()
	l.folder = path
	l.sources, l.waiting, l.seen = nil, 0, nil
	l.state, l.message = libStarting, ""
	if path == "" {
		l.state = libNone
	}
	l.needOpen, l.resetBackoff, l.lastUse = path != "", true, time.Now()
	l.changedLocked()
	l.mu.Unlock()
	log.Printf("library: folder %q", path)
	l.poke()
	return nil
}

// restart starts the helper again now (the Mac app's Restart, after a failure).
func (l *library) restart() {
	l.mu.Lock()
	l.restartNow, l.resetBackoff, l.needOpen, l.lastUse = true, true, l.folder != "", time.Now()
	l.mu.Unlock()
	l.poke()
}

// acquire is the helper for one search or read, started if it's stopped (about 40 ms plus the
// folder's open), or why the library can't be asked now. done must be called after the call.
func (l *library) acquire(ctx context.Context) (c *mcpClient, done func(), lerr *libraryError) {
	l.mu.Lock()
	l.inflight++
	l.lastUse = time.Now()
	done = func() {
		l.mu.Lock()
		l.inflight--
		l.lastUse = time.Now()
		l.mu.Unlock()
		l.poke() // the idle clock starts again
	}
	timeout := time.NewTimer(20 * time.Second)
	defer timeout.Stop()
	for {
		if l.client != nil && l.state == libReady {
			c = l.client
			l.mu.Unlock()
			return c, done, nil
		}
		if l.state != libReady && l.state != libStarting {
			msg := l.message
			switch {
			case l.state == libNone:
				msg = "No library is set up on this Mac."
			case msg == "":
				msg = "The library isn't available."
			}
			l.mu.Unlock()
			done()
			return nil, nil, libraryUnavailable(msg)
		}
		l.wanted = true
		changed := l.changed
		l.mu.Unlock()
		l.poke()
		select {
		case <-changed:
		case <-ctx.Done():
			done()
			return nil, nil, libraryUnavailable("The library is starting.")
		case <-timeout.C:
			done()
			return nil, nil, libraryUnavailable("The library is starting. Try again in a moment.")
		}
		l.mu.Lock()
	}
}

type runningHelper struct {
	client  *mcpClient
	started time.Time
	tail    *lastLines // the end of its stderr
}

// run keeps the helper running while it's needed, on the chosen folder, until ctx ends.
func (l *library) run(ctx context.Context) {
	var h *runningHelper
	stop := func(why string) {
		if h != nil {
			l.mu.Lock()
			l.client = nil
			l.changedLocked()
			l.mu.Unlock()
			if why != "" {
				log.Printf("library: the helper stopped (%s)", why)
			}
			h.client.stop()
			h = nil
		}
	}
	defer stop("")
	backoff := 2 * time.Second
	var retryAt time.Time
	var lastFailure string
	wait := func(d time.Duration) bool {
		var exited <-chan struct{}
		if h != nil {
			exited = h.client.done()
		}
		var after <-chan time.Time
		if d > 0 {
			t := time.NewTimer(d)
			defer t.Stop()
			after = t.C
		}
		select {
		case <-ctx.Done():
			return false
		case <-l.wake:
		case <-after:
		case <-exited:
		}
		return true
	}
	for ctx.Err() == nil {
		l.mu.Lock()
		folder := l.folder
		if l.resetBackoff {
			backoff, retryAt, l.resetBackoff = 2*time.Second, time.Time{}, false
		}
		restart, look := l.restartNow, l.lookNow
		l.restartNow, l.lookNow = false, false
		l.mu.Unlock()

		if h != nil {
			select {
			case <-h.client.done():
				why := exitReason(h)
				log.Printf("library: the helper exited: %s", why)
				if time.Since(h.started) > 5*time.Minute {
					backoff = 2 * time.Second
				}
				lastFailure, retryAt = why, time.Now().Add(backoff)
				backoff = min(backoff*2, 5*time.Minute)
				stop("")
				l.mu.Lock()
				l.needOpen = true
				l.mu.Unlock()
			default:
			}
		}
		if folder == "" {
			stop("no folder")
			l.mu.Lock()
			l.sources, l.waiting, l.seen, l.needOpen, l.wanted = nil, 0, nil, false, false
			l.setLocked(libNone, "")
			l.mu.Unlock()
			if !wait(0) {
				return
			}
			continue
		}
		if restart {
			stop("restart")
		}
		if look {
			l.lookAt(folder, h != nil)
		}

		l.mu.Lock()
		need := l.needOpen || l.wanted || l.inflight > 0
		idle := h != nil && !need && time.Since(l.lastUse) >= l.idle
		if idle {
			l.client = nil // under the lock: no search takes it now
			l.changedLocked()
		}
		l.mu.Unlock()
		if idle {
			stop("idle")
		}
		if h == nil && !need {
			if !wait(0) { // until asked
				return
			}
			continue
		}

		// The folder back after it was gone: a helper of its own, whatever it kept.
		l.mu.Lock()
		back := l.needOpen && (l.state == libFolderMissing || l.state == libNoAccess)
		l.mu.Unlock()
		if back {
			stop("the folder is back")
		}

		if h == nil {
			if d := time.Until(retryAt); d > 0 {
				l.set(libFailed, lastFailure)
				if !wait(d) {
					return
				}
				continue
			}
			l.mu.Lock()
			if l.state == libFailed {
				l.setLocked(libStarting, "")
			}
			l.mu.Unlock()
			started, err := l.start(ctx)
			if err != nil {
				if ctx.Err() != nil {
					return
				}
				lastFailure, retryAt = err.Error(), time.Now().Add(backoff)
				backoff = min(backoff*2, 5*time.Minute)
				l.mu.Lock()
				l.wanted = false
				l.setLocked(libFailed, lastFailure)
				l.mu.Unlock()
				continue
			}
			h = started
			l.mu.Lock()
			l.needOpen, l.lastUse = true, time.Now()
			l.mu.Unlock()
		}

		l.mu.Lock()
		open := l.needOpen
		l.mu.Unlock()
		if open {
			sig, _ := lookAtFolder(folder)
			state, message, waiting := l.open(ctx, h.client, folder)
			if state == "" { // the helper went: the loop sees it next
				continue
			}
			l.mu.Lock()
			l.needOpen, l.wanted = false, false
			l.waiting, l.seen = waiting, sig
			l.client = h.client
			l.setLocked(state, message)
			l.mu.Unlock()
		} else {
			l.mu.Lock()
			l.wanted = false
			l.mu.Unlock()
		}

		l.mu.Lock()
		next := l.idle - time.Since(l.lastUse)
		l.mu.Unlock()
		if !wait(max(next, time.Second)) {
			return
		}
	}
}

// lookAt is the cheap look at the folder, while nothing else tells the bridge how it is: a stat
// and a listing. Gone or refused, the library says so (and a running helper is told, so it
// closes its archives); back, or changed (a file added, removed, replaced, a drive mounted
// again), or with files that were still being copied, the helper opens it again.
func (l *library) lookAt(folder string, running bool) {
	sig, state := lookAtFolder(folder)
	name := filepath.Base(folder)
	l.mu.Lock()
	defer l.mu.Unlock()
	switch {
	case state == libFolderMissing || state == libNoAccess:
		if l.state == state {
			return
		}
		if running {
			l.needOpen = true // the helper's open fails too, and closes every archive
			return
		}
		l.sources, l.waiting, l.seen = nil, 0, nil
		msg := fmt.Sprintf("“%s” isn't there. Is its drive connected?", name)
		if state == libNoAccess {
			msg = fmt.Sprintf("Lantern isn't allowed to read “%s”.", name)
		}
		l.setLocked(state, msg)
	case l.state == libFolderMissing || l.state == libNoAccess || l.state == libFailed || l.waiting > 0 || !sig.equal(l.seen):
		l.needOpen = true
	}
}

// One ZIM file as the bridge sees it in a listing: the same name, size, time and file.
type zimFileSig struct {
	name       string
	size       int64
	mtime      int64
	dev, inode uint64
}

type folderSig []zimFileSig

func (a folderSig) equal(b folderSig) bool {
	return a != nil && b != nil && slices.Equal(a, b)
}

// lookAtFolder lists the folder's top-level ZIM files as the helper would (no ZIM opened).
func lookAtFolder(folder string) (folderSig, libraryState) {
	info, err := os.Stat(folder)
	switch {
	case errors.Is(err, fs.ErrPermission):
		return nil, libNoAccess
	case err != nil || !info.IsDir():
		return nil, libFolderMissing
	}
	entries, err := os.ReadDir(folder)
	if errors.Is(err, fs.ErrPermission) {
		return nil, libNoAccess
	} else if err != nil {
		return nil, libFolderMissing
	}
	sig := folderSig{}
	for _, e := range entries {
		n := e.Name()
		if strings.HasPrefix(n, ".") || len(n) < 5 || !strings.EqualFold(filepath.Ext(n), ".zim") {
			continue
		}
		fi, err := os.Stat(filepath.Join(folder, n))
		if err != nil || !fi.Mode().IsRegular() {
			continue
		}
		f := zimFileSig{name: n, size: fi.Size(), mtime: fi.ModTime().UnixNano()}
		if st, ok := fi.Sys().(*syscall.Stat_t); ok {
			f.dev, f.inode = uint64(st.Dev), st.Ino
		}
		sig = append(sig, f)
	}
	return sig, ""
}

var errHelperMissing = errors.New("Library search is missing from this copy of Lantern. Reinstall Lantern.")

// start runs the helper and waits until it answers (20 s), speaking protocol 1.
func (l *library) start(ctx context.Context) (*runningHelper, error) {
	bin := zimBinary()
	if !isFile(bin) {
		return nil, errHelperMissing
	}
	logPath := filepath.Join(l.logDir, "library.log")
	if info, err := os.Stat(logPath); err == nil && info.Size() > 5<<20 {
		_ = os.Remove(logPath)
	}
	logFile, err := os.OpenFile(logPath, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		return nil, err
	}
	tail := &lastLines{max: 30}
	fmt.Fprintf(logFile, "--- %s %s\n", time.Now().Format(time.DateTime), bin)
	c, err := startMCP(bin, nil, os.Environ(), io.MultiWriter(logFile, tail), l.silence)
	if err != nil {
		logFile.Close()
		return nil, fmt.Errorf("Library search didn't start: %v.", err)
	}
	go func() { <-c.done(); logFile.Close() }()
	log.Printf("library: started %s (pid %d)", bin, c.pid())
	hctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	raw, err := c.call(hctx, "initialize", map[string]any{
		"protocolVersion": "2025-06-18", "capabilities": map[string]any{},
		"clientInfo": map[string]any{"name": "lantern-bridge", "version": version},
	})
	var hello struct {
		ServerInfo struct{ Name, Version string } `json:"serverInfo"`
		Protocol   int                            `json:"protocol"`
	}
	if err == nil {
		_ = json.Unmarshal(raw, &hello)
		_ = c.notify("notifications/initialized", nil)
	}
	switch {
	case err != nil:
		c.stop()
		if line := tail.last(""); line != "" {
			return nil, errors.New(line)
		}
		if errors.Is(err, context.DeadlineExceeded) {
			return nil, errors.New("Library search didn't answer.")
		}
		return nil, fmt.Errorf("Library search didn't start: %v.", err)
	case hello.ServerInfo.Name != "lantern-zim" || hello.Protocol != zimProtocol:
		c.stop()
		log.Printf("library: the helper is %q protocol %d, not lantern-zim protocol %d", hello.ServerInfo.Name, hello.Protocol, zimProtocol)
		return nil, errors.New("Library search doesn't match this Lantern. Reinstall Lantern.")
	}
	l.mu.Lock()
	l.serverVersion = hello.ServerInfo.Version
	l.mu.Unlock()
	return &runningHelper{client: c, started: time.Now(), tail: tail}, nil
}

// open asks the helper to list the folder again, and says how the library stands. It returns ""
// when the helper went (exited, or killed for its silence).
func (l *library) open(ctx context.Context, c *mcpClient, folder string) (libraryState, string, int) {
	name := filepath.Base(folder)
	octx, cancel := context.WithTimeout(ctx, 2*time.Minute) // opening a dozen big archives, cold
	defer cancel()
	raw, err := c.call(octx, "open", map[string]any{"folder": folder, "settle": 60})
	var rerr *rpcError
	switch {
	case errors.As(err, &rerr) && rerr.Code == zimFolderMissing:
		l.setSources(nil)
		return libFolderMissing, fmt.Sprintf("“%s” isn't there. Is its drive connected?", name), 0
	case errors.As(err, &rerr) && rerr.Code == zimNoAccess:
		l.setSources(nil)
		return libNoAccess, fmt.Sprintf("Lantern isn't allowed to read “%s”.", name), 0
	case errors.As(err, &rerr):
		return libFailed, rerr.Message, 0
	case errors.Is(err, context.DeadlineExceeded):
		return libFailed, fmt.Sprintf("“%s” took too long to open.", name), 0
	case err != nil:
		return "", "", 0
	}
	var lib struct {
		Sources []librarySource `json:"sources"`
		Waiting []string        `json:"waiting"`
	}
	if err := json.Unmarshal(raw, &lib); err != nil {
		return libFailed, "Library search answered something this Lantern can't read.", 0
	}
	l.setSources(lib.Sources)
	waiting := len(lib.Waiting)
	switch {
	case len(lib.Sources) > 0:
		return libReady, "", waiting
	case waiting == 1:
		return libEmpty, fmt.Sprintf("1 file in “%s” is still copying.", name), waiting
	case waiting > 1:
		return libEmpty, fmt.Sprintf("%d files in “%s” are still copying.", waiting, name), waiting
	}
	return libEmpty, fmt.Sprintf("No ZIM files in “%s”.", name), 0
}

func (l *library) setSources(s []librarySource) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.sources = s
}

// exitReason is the helper's last line on stderr, or how it exited.
func exitReason(h *runningHelper) string {
	if line := h.tail.last(""); line != "" {
		return line
	}
	if err := h.client.exitError(); err != nil {
		return "Library search stopped (" + err.Error() + ")."
	}
	return "Library search stopped."
}
