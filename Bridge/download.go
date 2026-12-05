package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"io"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"sync"
	"syscall"
)

// Downloads: the only way a model gets onto this Mac (serving never downloads: it starts with
// --offline). One at a time, in the order asked, through Splash's own installer:
//
//	python3 -u install/models.py --model <id> [--draft-model <d>] prepare --json-progress
//
// which prints {"event": "download", "repo", "done", "total"} per repository as it goes, then
// {"event": "prepared"} or {"event": "error", "message"}. It runs beside the serving Splash.
type downloadJob struct {
	id          string
	done, total int64 // over every repository so far
	repos       map[string][2]int64
	pid         int // its process group, once running
}

type downloads struct {
	mu       sync.Mutex
	queue    []*downloadJob    // the first is running
	failures map[string]string // why a model's last download failed, until it's tried again
}

// job is a copy of id's job while it's queued or running, else nil.
func (d *downloads) job(id string) *downloadJob {
	d.mu.Lock()
	defer d.mu.Unlock()
	for _, j := range d.queue {
		if j.id == id {
			c := *j
			return &c
		}
	}
	return nil
}

func (d *downloads) failure(id string) string {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.failures[id]
}

func (d *downloads) fail(id, why string) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.failures == nil {
		d.failures = map[string]string{}
	}
	d.failures[id] = why
}

func (d *downloads) clearFailure(id string) {
	d.mu.Lock()
	defer d.mu.Unlock()
	delete(d.failures, id)
}

var errNoInstaller = errors.New("Splash isn't installed.")

// download queues m's download, unless it's queued already or installed.
func (s *splash) download(m catalogModel) error {
	bin, libexec, _ := s.where()
	if bin == "" {
		return errNoInstaller
	}
	if libexec == "" || s.installed(m) {
		return nil // Splash fetches it as it starts (no installer), or it's here
	}
	d := &s.downloads
	d.mu.Lock()
	defer d.mu.Unlock()
	if slices.ContainsFunc(d.queue, func(j *downloadJob) bool { return j.id == m.ID }) {
		return nil
	}
	delete(d.failures, m.ID)
	d.queue = append(d.queue, &downloadJob{id: m.ID, repos: map[string][2]int64{}})
	if len(d.queue) == 1 {
		go s.runDownload(d.queue[0], libexec)
	}
	return nil
}

// cancelDownload stops id's download, or takes it off the queue (or off the downloads waiting
// for an install, which goes on). What it fetched stays in the Hub's cache, so a download
// started again goes on from there.
func (s *splash) cancelDownload(id string) {
	s.dropAfterInstall(id)
	d := &s.downloads
	d.mu.Lock()
	defer d.mu.Unlock()
	i := slices.IndexFunc(d.queue, func(j *downloadJob) bool { return j.id == id })
	if i < 0 {
		return
	}
	if j := d.queue[i]; i == 0 && j.pid > 0 {
		_ = syscall.Kill(-j.pid, syscall.SIGINT) // as Ctrl+C: the installer stops cleanly
	}
	d.queue = slices.Delete(d.queue, i, i+1)
	if i == 0 {
		s.startNextLocked()
	}
}

func (s *splash) startNextLocked() {
	if len(s.downloads.queue) > 0 {
		_, libexec, _ := s.where()
		go s.runDownload(s.downloads.queue[0], libexec)
	}
}

func (s *splash) runDownload(job *downloadJob, libexec string) {
	m := catalogEntry(job.id)
	if m == nil || libexec == "" {
		s.finishDownload(job, "Splash isn't installed.")
		return
	}
	logFile, err := os.OpenFile(filepath.Join(s.dir, "download.log"), os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600) // the last download's
	if err != nil {
		s.finishDownload(job, err.Error())
		return
	}
	defer logFile.Close()
	tail := &lastLines{max: 30}
	cmd := exec.Command(filepath.Join(libexec, "python", "bin", "python3"), installerArgs(libexec, *m, "prepare", "--json-progress")...)
	stdout, _ := cmd.StdoutPipe()
	cmd.Stderr = io.MultiWriter(logFile, tail)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	if err := cmd.Start(); err != nil {
		s.finishDownload(job, "The download didn't start: "+err.Error())
		return
	}
	log.Printf("download: %s (pid %d)", m.ID, cmd.Process.Pid)
	s.downloads.mu.Lock()
	job.pid = cmd.Process.Pid
	cancelled := !slices.Contains(s.downloads.queue, job) // cancelled while it started
	s.downloads.mu.Unlock()
	s.mu.Lock()
	life := s.life
	s.mu.Unlock()
	stop := make(chan struct{})
	defer close(stop)
	go func() {
		select {
		case <-life.Done(): // the bridge is stopping
			_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGINT)
		case <-stop:
		}
	}()
	if cancelled {
		_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGINT)
	}

	var failure string
	prepared := false
	lines := bufio.NewScanner(io.TeeReader(stdout, logFile))
	lines.Buffer(make([]byte, 0, 64<<10), 1<<20)
	for lines.Scan() {
		var e struct {
			Event   string `json:"event"`
			Repo    string `json:"repo"`
			Done    int64  `json:"done"`
			Total   int64  `json:"total"`
			Message string `json:"message"`
		}
		if json.Unmarshal(lines.Bytes(), &e) != nil {
			continue // the installer's own words, kept in the log
		}
		switch e.Event {
		case "download":
			s.downloads.mu.Lock()
			job.repos[e.Repo] = [2]int64{e.Done, e.Total}
			job.done, job.total = 0, 0
			for _, r := range job.repos {
				job.done, job.total = job.done+r[0], job.total+r[1]
			}
			s.downloads.mu.Unlock()
		case "error":
			failure = e.Message
		case "prepared":
			prepared = true
		}
	}
	err = cmd.Wait()
	if !prepared && failure == "" {
		failure = tail.reason()
		if failure == "" && err != nil {
			failure = "The download stopped: " + err.Error()
		}
	}
	s.finishDownload(job, failure)
}

// finishDownload takes job off the queue (unless it was cancelled, which did), keeps why it
// failed, starts the next and wakes the run loop: the current model may be here now.
func (s *splash) finishDownload(job *downloadJob, failure string) {
	d := &s.downloads
	d.mu.Lock()
	i := slices.Index(d.queue, job)
	if i < 0 {
		d.mu.Unlock()
		log.Printf("download: %s cancelled", job.id)
		return
	}
	d.queue = slices.Delete(d.queue, i, i+1)
	if failure != "" {
		if d.failures == nil {
			d.failures = map[string]string{}
		}
		d.failures[job.id] = failure
		log.Printf("download: %s failed: %s", job.id, failure)
	} else {
		log.Printf("download: %s installed", job.id)
	}
	if i == 0 {
		s.startNextLocked()
	}
	d.mu.Unlock()
	s.noteUnsupported(job.id, failure)
	s.poke()
}
