package main

import (
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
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
	if s.cancelServe != nil {
		s.cancelServe()
	}
	go s.runInstall(brew, verb)
	return nil
}

func (s *splash) runInstall(brew, verb string) {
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
	if failure != "" {
		s.installErr = "Splash wasn't installed: " + failure
		log.Printf("install: %s", s.installErr)
	} else {
		log.Printf("install: brew %s %s done", verb, splashFormula)
	}
	s.mu.Unlock()
	s.poke()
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
