// SPDX-License-Identifier: GPL-3.0-or-later

package main

import (
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"time"
)

// Installing Splash, from the Mac app's Install Splash or Update Splash: Homebrew, by its absolute
// path (a login agent's PATH has no /opt/homebrew/bin), with its tap brought up to date first, as
// the tap is otherwise as old as the last `brew update`:
//
//	brew update; brew install incoai/tap/splash     (missing)
//	brew update; brew upgrade incoai/tap/splash     (installed: the newest, for newer models)
//
// Its output goes to install.log, and its last line is Splash's message while it works. The
// Splash serving stops for it and starts again, the new one, after.
//
// A download asked for with update_splash (a model this Splash can't serve, or no Splash yet)
// starts an install, or joins the one running, and waits in afterInstall: when the install is
// done the model is downloaded if the new Splash can serve it, else it fails saying why.
const splashFormula = "incoai/tap/splash"

var errNoHomebrew = errors.New("Homebrew isn't installed: get it from brew.sh, then install Splash.")

// brewPath is Homebrew's `brew`, or "" without it. LANTERN_BREW_BIN stands in for it (the e2e).
func brewPath() string {
	paths := []string{"/opt/homebrew/bin/brew", "/usr/local/bin/brew"}
	if p := os.Getenv("LANTERN_BREW_BIN"); p != "" {
		paths = []string{p}
	}
	for _, p := range paths {
		if isFile(p) {
			return p
		}
	}
	return ""
}

// install starts installing or updating Splash, unless it's already at it.
func (s *splash) install() error {
	brew := brewPath()
	if brew == "" {
		return errNoHomebrew
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.installing {
		return nil
	}
	verb := "upgrade"
	if s.bin == "" {
		verb = "install"
	}
	s.installing, s.installErr = true, ""
	s.setLocked(splashInstalling, "Updating Homebrew…")
	s.stopServingLocked()
	go s.runInstall(brew, verb)
	return nil
}

// downloadAfterInstall installs or updates Splash (unless that's under way) and downloads m once
// it's done.
func (s *splash) downloadAfterInstall(m catalogModel) error {
	if brewPath() == "" {
		return errNoHomebrew
	}
	s.downloads.clearFailure(m.ID)
	s.mu.Lock()
	if !slices.Contains(s.afterInstall, m.ID) {
		s.afterInstall = append(s.afterInstall, m.ID)
	}
	s.mu.Unlock()
	log.Printf("download: %s after Splash is installed or updated", m.ID)
	return s.install()
}

// waitsForInstall says whether id downloads once the install running now is done.
func (s *splash) waitsForInstall(id string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return slices.Contains(s.afterInstall, id)
}

// dropAfterInstall forgets id's download after the install (Cancel); the install goes on.
func (s *splash) dropAfterInstall(id string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	i := slices.Index(s.afterInstall, id)
	if i >= 0 {
		s.afterInstall = slices.Delete(s.afterInstall, i, i+1)
	}
	return i >= 0
}

func (s *splash) runInstall(brew, verb string) {
	// The Splash serving stops first, all of it, so Homebrew never replaces it under a running
	// engine (and the run loop starts nothing until the install is done).
	s.waitServeStopped()
	failure := ""
	logFile, err := os.OpenFile(filepath.Join(s.dir, "install.log"), os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		failure = err.Error()
	} else {
		defer logFile.Close()
		// A tap that can't be updated (offline) still installs what it has.
		if err := s.brew(brew, logFile, "update"); err != nil {
			log.Printf("install: brew update: %v", err)
		}
		if err := s.brew(brew, logFile, verb, splashFormula); err != nil {
			failure = err.Error()
		}
	}
	s.mu.Lock()
	s.installing = false
	waiting := s.afterInstall
	s.afterInstall = nil
	if failure != "" {
		s.installErr = "Splash wasn't installed: " + failure
		log.Printf("install: %s", s.installErr)
	} else {
		log.Printf("install: brew %s %s done", verb, splashFormula)
	}
	installErr := s.installErr
	s.mu.Unlock()
	if len(waiting) > 0 {
		s.downloadWaiting(waiting, installErr)
	}
	s.poke()
}

// downloadWaiting starts the downloads that waited for an install: each if the new Splash can
// serve it, else it fails saying why (the install's failure, or Splash still too old).
func (s *splash) downloadWaiting(ids []string, installErr string) {
	if installErr == "" {
		_ = s.locate() // the new Splash, before the run loop looks
	}
	_, _, v := s.where()
	for _, id := range ids {
		m := catalogEntry(id)
		if m == nil {
			continue
		}
		why := installErr
		if why == "" {
			if ok, unsupported := s.supported(*m); !ok {
				why = unsupported
				if v != "" {
					why = "Splash " + v + " is the newest Homebrew has, and it can't serve " + m.Name + " yet."
				}
			} else if err := s.download(*m); err != nil {
				why = err.Error()
			}
		}
		if why != "" {
			s.downloads.fail(id, why)
			log.Printf("download: %s after the install: %s", id, why)
		}
	}
}

// brew runs one Homebrew command, its last line shown as Splash's message as it goes. Its error
// is Homebrew's own last `Error:` line, else its last line.
func (s *splash) brew(brew string, logFile io.Writer, args ...string) error {
	fmt.Fprintf(logFile, "$ brew %s\n", strings.Join(args, " "))
	tail := &lastLines{max: 30, onLine: func(line string) {
		s.mu.Lock()
		if s.installing {
			s.status.Message = line
		}
		s.mu.Unlock()
	}}
	cmd := exec.Command(brew, args...)
	cmd.Env = append(os.Environ(),
		"PATH=/opt/homebrew/bin:/opt/homebrew/sbin:/usr/bin:/bin:/usr/sbin:/sbin",
		"NONINTERACTIVE=1", "HOMEBREW_NO_ENV_HINTS=1")
	cmd.Stdout = io.MultiWriter(logFile, tail)
	cmd.Stderr = cmd.Stdout
	if err := cmd.Run(); err != nil {
		if line := tail.last("Error:"); line != "" {
			return errors.New(line)
		}
		return err
	}
	return nil
}

// waitServeStopped waits (up to a minute) until no Splash this bridge started is running.
func (s *splash) waitServeStopped() {
	for range 600 {
		s.mu.Lock()
		running := s.cancelServe != nil || s.unloading
		s.mu.Unlock()
		if !running {
			return
		}
		time.Sleep(100 * time.Millisecond)
	}
}
