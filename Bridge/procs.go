// SPDX-License-Identifier: GPL-3.0-or-later

package main

import (
	"encoding/json"
	"fmt"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// Splash's processes. `splash serve` is a Python launcher that becomes the server (it holds the
// port) and starts the native engine as its child (`libexec/engine/splash serve-native <model>`,
// which holds the model's memory and has no --port of its own). The bridge starts it in a process
// group of its own and stops it as a tree: the group, and every descendant, until all of it has
// exited. At most one Splash serves the bridge's port, and none starts before the last has gone.

type proc struct {
	pid, ppid, pgid int
	zombie          bool
	command         string
}

// listProcs is every process on the Mac (ps). Zombies have exited: they hold no memory.
func listProcs() []proc {
	out, err := exec.Command("/bin/ps", "-axww", "-o", "pid=,ppid=,pgid=,stat=,command=").Output()
	if err != nil {
		return nil
	}
	var procs []proc
	for _, line := range strings.Split(string(out), "\n") {
		f := strings.Fields(line)
		if len(f) < 5 {
			continue
		}
		pid, e1 := strconv.Atoi(f[0])
		ppid, e2 := strconv.Atoi(f[1])
		pgid, e3 := strconv.Atoi(f[2])
		if e1 != nil || e2 != nil || e3 != nil {
			continue
		}
		procs = append(procs, proc{pid: pid, ppid: ppid, pgid: pgid, zombie: strings.HasPrefix(f[3], "Z"),
			command: strings.Join(f[4:], " ")})
	}
	return procs
}

// tree is pids and the members of groups, with all their descendants, that are still running.
func tree(procs []proc, pids, groups []int) []int {
	in := map[int]bool{}
	for _, p := range procs {
		if !p.zombie && p.pid != os.Getpid() && p.pid > 1 && (slices.Contains(pids, p.pid) || slices.Contains(groups, p.pgid)) {
			in[p.pid] = true
		}
	}
	for grew := true; grew; {
		grew = false
		for _, p := range procs {
			if !p.zombie && !in[p.pid] && in[p.ppid] && p.pid != os.Getpid() {
				in[p.pid], grew = true, true
			}
		}
	}
	out := make([]int, 0, len(in))
	for pid := range in {
		out = append(out, pid)
	}
	slices.Sort(out)
	return out
}

// stopTree stops pids and groups (each a process group to signal as one, its leader's pid) and
// their descendants: SIGINT, as Ctrl+C would (once: Splash takes a second one as "kill the engine
// now"), then SIGKILL to whatever is left after grace, and returns only once all of it has exited.
// Splash gives its engine 15 s after SIGTERM before killing it itself, so grace is longer.
func stopTree(pids, groups []int, grace time.Duration) {
	left := tree(listProcs(), pids, groups)
	if len(left) == 0 {
		return
	}
	signalTree(left, groups, syscall.SIGINT)
	if waitGone(pids, groups, grace) {
		return
	}
	left = tree(listProcs(), pids, groups)
	log.Printf("splash: killing what didn't stop in %s: %v", grace, left)
	signalTree(left, groups, syscall.SIGKILL)
	if !waitGone(pids, groups, 30*time.Second) {
		log.Printf("splash: still exiting after SIGKILL: %v", tree(listProcs(), pids, groups))
	}
}

// signalTree signals each group once, and each process outside those groups.
func signalTree(left, groups []int, sig syscall.Signal) {
	procs := listProcs()
	signalled := map[int]bool{}
	for _, g := range groups {
		if g > 1 && syscall.Kill(-g, sig) == nil {
			signalled[g] = true
		}
	}
	for _, pid := range left {
		i := slices.IndexFunc(procs, func(p proc) bool { return p.pid == pid })
		if i >= 0 && signalled[procs[i].pgid] {
			continue
		}
		_ = syscall.Kill(pid, sig)
	}
}

// waitGone waits up to d for the tree to exit, and says whether it has.
func waitGone(pids, groups []int, d time.Duration) bool {
	deadline := time.Now().Add(d)
	for {
		if len(tree(listProcs(), pids, groups)) == 0 {
			return true
		}
		if time.Now().After(deadline) {
			return false
		}
		time.Sleep(200 * time.Millisecond)
	}
}

// What splash.pid keeps about the Splash this bridge runs: enough for the next bridge to stop it
// if this one dies without doing so, the engine included once its launcher has gone.
type pidRecord struct {
	Bridge int    `json:"bridge"`
	Port   int    `json:"port"`
	Model  string `json:"model,omitempty"`
	Group  int    `json:"pgid"` // the launcher's pid: Splash runs in a process group of its own
	Pids   []int  `json:"pids"` // the launcher, the engine and any other process of its tree
}

func (s *splash) pidPath() string { return filepath.Join(s.dir, "splash.pid") }

func (s *splash) readPidRecord() *pidRecord {
	data, err := os.ReadFile(s.pidPath())
	if err != nil {
		return nil
	}
	var r pidRecord
	if json.Unmarshal(data, &r) != nil {
		// Bridge 0.3.1 and older: the launcher's pid alone.
		pid, err := strconv.Atoi(strings.TrimSpace(string(data)))
		if err != nil || pid <= 1 {
			return nil
		}
		r = pidRecord{Group: pid, Pids: []int{pid}, Port: s.port}
	}
	return &r
}

// writePidRecord keeps the Splash tree led by leader in splash.pid.
func (s *splash) writePidRecord(leader int, model string) {
	r := pidRecord{Bridge: os.Getpid(), Port: s.port, Model: model, Group: leader,
		Pids: tree(listProcs(), []int{leader}, []int{leader})}
	if len(r.Pids) == 0 {
		r.Pids = []int{leader}
	}
	data, _ := json.Marshal(r)
	_ = writePrivate(s.pidPath(), data)
}

// removePidRecord removes splash.pid if it's still about leader's Splash (another bridge, the
// one replacing this, may have written its own since).
func (s *splash) removePidRecord(leader int) {
	if r := s.readPidRecord(); r != nil && r.Group == leader && r.Bridge == os.Getpid() {
		_ = os.Remove(s.pidPath())
	}
}

func isSplash(command string) bool { return strings.Contains(strings.ToLower(command), "splash") }

// servesPort says whether a command line has --port <port>.
func servesPort(command string, port int) bool {
	want := strconv.Itoa(port)
	f := strings.Fields(command)
	for i, a := range f {
		if (a == "--port" && i+1 < len(f) && f[i+1] == want) || a == "--port="+want {
			return true
		}
	}
	return false
}

// leftovers finds any Splash on the bridge's port that this bridge isn't running: the one in
// splash.pid (a bridge that died, or the one this replaces, still stopping), its engine even if
// its launcher has gone (by pid, or by its process group), any `splash … --port <ours>`, and
// whatever holds the port that is a Splash. Never a Splash on another port (the user's own).
// It returns the processes, the process groups to signal as a whole, and the model, if known.
func (s *splash) leftovers() (pids, groups []int, model string) {
	procs := listProcs()
	find := func(pid int) *proc {
		for i := range procs {
			if procs[i].pid == pid {
				return &procs[i]
			}
		}
		return nil
	}
	addGroup := func(g int) {
		if g > 1 && !slices.Contains(groups, g) {
			groups = append(groups, g)
		}
	}
	add := func(p *proc) {
		if p == nil || p.zombie || p.pid <= 1 || p.pid == os.Getpid() || !isSplash(p.command) || slices.Contains(pids, p.pid) {
			return
		}
		pids = append(pids, p.pid)
		if p.pgid == p.pid {
			addGroup(p.pgid) // a Splash leading its own group, as the bridge starts it
		}
	}
	if r := s.readPidRecord(); r != nil && (r.Port == 0 || r.Port == s.port) {
		model = r.Model
		for _, pid := range r.Pids {
			add(find(pid))
		}
		if r.Group > 1 {
			for i := range procs {
				if procs[i].pgid == r.Group && isSplash(procs[i].command) {
					add(&procs[i])
					addGroup(r.Group)
				}
			}
		}
	}
	for i := range procs {
		if isSplash(procs[i].command) && servesPort(procs[i].command, s.port) {
			add(&procs[i])
		}
	}
	for _, pid := range listeners(s.port) {
		add(find(pid))
	}
	if len(pids) == 0 {
		groups = nil
	}
	return pids, groups, model
}

// clearLeftovers stops any Splash on the bridge's port it isn't running, and waits until it has
// gone, so its memory is free before another starts.
func (s *splash) clearLeftovers() {
	pids, groups, model := s.leftovers()
	if len(pids) == 0 {
		if r := s.readPidRecord(); r != nil && r.Bridge != os.Getpid() {
			_ = os.Remove(s.pidPath()) // about a Splash that has gone
		}
		return
	}
	log.Printf("splash: stopping one left running on :%d (pids %v, groups %v)", s.port, pids, groups)
	s.setUnloading(model, true)
	defer s.setUnloading("", false)
	stopTree(pids, groups, splashStopGrace)
	if r := s.readPidRecord(); r != nil && r.Bridge != os.Getpid() {
		_ = os.Remove(s.pidPath())
	}
	log.Printf("splash: the one left running has stopped")
}

// setUnloading notes the Splash being stopped (its model, "" when unknown), for the catalog.
func (s *splash) setUnloading(model string, on bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.unloading, s.unloadingModel = on, model
}

func (s *splash) unloadingNow() (bool, string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.unloading, s.unloadingModel
}

// unloadingText is what the Mac shows while a Splash stops: "Unloading Inkling 2 Mini…".
func unloadingText(model string) string {
	if model == "" {
		return "Unloading the last model…"
	}
	return fmt.Sprintf("Unloading %s…", displayName(model))
}
