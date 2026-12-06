// SPDX-License-Identifier: GPL-3.0-or-later

package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/sys/unix"
)

// The models a Mac can serve, one at a time. Devices see this list as the catalog (README), and
// picking one switches Splash to it for every device. Model ids name what Splash installs and
// what devices store, so they never change.
//
// A model may come in variants for Macs with less memory (Splash's suggested-models.tsv lists
// each with the smallest Mac it's meant for): they share Family and Name, are listed most memory
// first, and a Mac offers the first its memory fits (offered). Each variant is its own model id,
// download and installation, as Splash sees it.
type catalogModel struct {
	ID     string // what `splash serve --model` takes
	Family string // the variants of one model share it
	Name   string
	// Shown beside the name for a variant smaller than the model's own ("compact"); empty for it.
	Variant string
	Draft   string // the DFlash2 drafter's repository; empty for the family's own
	// The family's name as Splash's installer knows it (install/families.py): a Splash that
	// doesn't name it can't serve the model.
	Marker    string
	MinSplash string // the first Splash that serves it, when known
	MinMemory int    // GB of memory the Mac needs (suggested-models.tsv's MEMORY); 0 for any
	// About what a download fetches (model, projector and drafter), until Splash's own list says.
	DownloadBytes int64
}

const gb = 1_000_000_000

var catalogModels = []catalogModel{
	{ID: "unsloth/Inkling-2-Mini-GGUF:UD-Q4_K_M", Family: "inkling", Name: "Inkling 2 Mini", Draft: "incoai/Inkling-2-Mini-DFlash2",
		Marker: "Inkling-2-Mini", MinSplash: "1.7.3", MinMemory: 36, DownloadBytes: 18 * gb},
	{ID: "unsloth/Inkling-2-Mini-GGUF:UD-IQ3_XXS", Family: "inkling", Name: "Inkling 2 Mini", Variant: "compact", Draft: "incoai/Inkling-2-Mini-DFlash2",
		Marker: "Inkling-2-Mini", MinSplash: "1.7.3", MinMemory: 24, DownloadBytes: 13 * gb},
	// Not in Splash's list (its smallest is for 24 GB): fits a 16 GB Mac's 12 GiB budget with vision.
	{ID: "unsloth/Inkling-2-Mini-GGUF:UD-Q2_K_XL", Family: "inkling", Name: "Inkling 2 Mini", Variant: "compact", Draft: "incoai/Inkling-2-Mini-DFlash2",
		Marker: "Inkling-2-Mini", MinSplash: "1.7.3", MinMemory: 16, DownloadBytes: 10_800_000_000},
	{ID: "unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M", Family: "qwen4", Name: "Qwen 4 35B-A3B", Draft: "RadixArk/Qwen4-35B-A3B-Dflash2",
		Marker: "Qwen4-35B-A3B", MinSplash: "1.7.6", MinMemory: 24, DownloadBytes: 37 * gb},
}

// offered is the variant of m's model this Mac offers: the first its memory fits, or nil.
func offered(m catalogModel) *catalogModel {
	for i := range catalogModels {
		if v := &catalogModels[i]; v.Family == m.Family {
			if ok, _ := fitsMemory(*v); ok {
				return v
			}
		}
	}
	return nil
}

// resolveVariant is the model asked for by id, as this Mac serves it: another variant of it when
// that's the one its memory fits (a device asking for the model by an id it saw elsewhere).
func resolveVariant(id string) *catalogModel {
	m := catalogEntry(id)
	if m == nil {
		return nil
	}
	if o := offered(*m); o != nil {
		return o
	}
	return m
}

func catalogEntry(id string) *catalogModel {
	for i := range catalogModels {
		if catalogModels[i].ID == id {
			return &catalogModels[i]
		}
	}
	return nil
}

// splashArgs are the one place Splash's launch arguments live. The model stays resident (no idle
// release), only this Mac can reach it, and there's no chat page: devices come through the bridge.
// offline starts what's installed without asking the Hub (so serving never downloads).
func splashArgs(port int, m catalogModel, offline bool) []string {
	args := []string{"serve", "--model", m.ID}
	if m.Draft != "" {
		args = append(args, "--draft-model", m.Draft)
	}
	if offline {
		args = append(args, "--offline")
	}
	return append(args, "--host", "127.0.0.1", "--port", strconv.Itoa(port), "--idle-release", "off", "--no-webui")
}

// installerArgs run Splash's own installer (install/models.py) for m: `link`, `prepare`.
func installerArgs(libexec string, m catalogModel, command ...string) []string {
	args := []string{"-u", filepath.Join(libexec, "install", "models.py"), "--model", m.ID}
	if m.Draft != "" {
		args = append(args, "--draft-model", m.Draft)
	}
	return append(args, command...)
}

// What one Splash's installer knows: read once per Splash (its libexec folder and version).
type splashKnowledge struct {
	families string            // install/families.py
	sizes    map[string]int64  // suggested-models.tsv: download bytes by model id
	links    map[string]string // the installed model's folder, by model id
}

type knowledgeCache struct {
	mu  sync.Mutex
	key string
	k   *splashKnowledge
}

func (c *knowledgeCache) get(libexec, version string) *splashKnowledge {
	c.mu.Lock()
	defer c.mu.Unlock()
	if key := libexec + "@" + version; c.k == nil || c.key != key {
		c.key, c.k = key, readKnowledge(libexec)
	}
	return c.k
}

func readKnowledge(libexec string) *splashKnowledge {
	k := &splashKnowledge{sizes: map[string]int64{}, links: map[string]string{}}
	families, _ := os.ReadFile(filepath.Join(libexec, "install", "families.py"))
	k.families = string(families)
	if f, err := os.Open(filepath.Join(libexec, "install", "suggested-models.tsv")); err == nil {
		defer f.Close()
		sc := bufio.NewScanner(f)
		for sc.Scan() {
			// MODEL, NAME, MEMORY, SIZE (whole GB), ABOUT
			cols := strings.Split(sc.Text(), "\t")
			if len(cols) >= 4 && !strings.HasPrefix(cols[0], "#") {
				k.families += "\n" + cols[1]
				if n, err := strconv.ParseInt(cols[3], 10, 64); err == nil {
					k.sizes[cols[0]] = n * gb
				}
			}
		}
	}
	return k
}

// link asks the installer where m is installed (a folder holding model.json once it is).
func (c *knowledgeCache) link(libexec, version string, m catalogModel) string {
	k := c.get(libexec, version)
	c.mu.Lock()
	path, ok := k.links[m.ID]
	c.mu.Unlock()
	if ok {
		return path
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, filepath.Join(libexec, "python", "bin", "python3"), installerArgs(libexec, m, "link")...).Output()
	if err != nil {
		return ""
	}
	path = strings.TrimSpace(string(out))
	c.mu.Lock()
	k.links[m.ID] = path
	c.mu.Unlock()
	return path
}

// memoryGB is this Mac's memory, in GB as Apple counts it (1024³). LANTERN_MEMORY_GB stands in
// for it (the e2e: a Mac too small for a model).
var memoryGB = sync.OnceValue(func() int {
	if v, err := strconv.Atoi(os.Getenv("LANTERN_MEMORY_GB")); err == nil && v > 0 {
		return v
	}
	n, err := unix.SysctlUint64("hw.memsize")
	if err != nil {
		return 0
	}
	return int(n >> 30)
})

// The catalog as devices and the Mac app see it (README: "The catalog").
type catalog struct {
	Name           string          `json:"name"`
	Bridge         string          `json:"bridge"`
	CanSwitch      bool            `json:"can_switch"`
	Current        string          `json:"current"`
	TailnetAddress string          `json:"tailnet_address,omitempty"`
	Splash         catalogSplash   `json:"splash"`
	Models         []catalogStatus `json:"models"`
	// The library (bridge 0.4.0 on): devices offer its tools when it's ready.
	Library *libraryStatus `json:"library,omitempty"`
}

type catalogSplash struct {
	State    splashState `json:"state"`
	Message  string      `json:"message"`
	Version  string      `json:"version"`
	Homebrew bool        `json:"homebrew"`
	// How the last Install or Update Splash failed, until one works.
	InstallError string `json:"install_error,omitempty"`
}

type modelState string

const (
	modelServing      modelState = "serving"
	modelLoading      modelState = "loading"
	modelInstalled    modelState = "installed"
	modelNotInstalled modelState = "not_installed"
	modelDownloading  modelState = "downloading"
	modelUnsupported  modelState = "unsupported"
	modelFailed       modelState = "failed"
)

type catalogStatus struct {
	ID        string     `json:"id"`
	Name      string     `json:"name"`
	Variant   string     `json:"variant,omitempty"` // beside the name: "compact" (bridge 0.3.3 on)
	State     modelState `json:"state"`
	Installed bool       `json:"installed"`
	Current   bool       `json:"current"`
	Message   string     `json:"message"`
	// What a loading or paused model is waiting for (0.3.2 on; omitted otherwise): "unloading"
	// (the last model's Splash is still exiting), "loading", "preparing" (a download that paused
	// serving) or "paused" (the current model, while one is prepared). Message says it for people.
	Phase         string   `json:"phase,omitempty"`
	Progress      *float64 `json:"progress,omitempty"`
	BytesDone     int64    `json:"bytes_done,omitempty"`
	BytesTotal    int64    `json:"bytes_total,omitempty"`
	DownloadBytes int64    `json:"download_bytes,omitempty"`
	MinMemoryGB   int      `json:"min_memory_gb,omitempty"`
	// A download of it installs or updates Splash first, when asked with update_splash: Splash
	// is missing or too old for it, and Homebrew is here.
	UpdateSplash bool `json:"update_splash,omitempty"`
	// While serving: what it can do, from Splash.
	Vision        bool `json:"vision,omitempty"`
	Tools         bool `json:"tools,omitempty"`
	Thinking      bool `json:"thinking,omitempty"`
	ContextLength int  `json:"context_length,omitempty"`
}

// catalog is the one answer to "what can this Mac serve, and what is it doing".
func (b *bridge) catalog() catalog {
	s := b.splash
	st := s.snapshot()
	c := catalog{
		Name: b.name(), Bridge: version, CanSwitch: !s.adopted, Current: st.Model,
		TailnetAddress: b.tailnet.address(b.port()),
		Splash:         catalogSplash{State: st.State, Message: st.Message, Version: st.Version, Homebrew: brewPath() != "", InstallError: s.installError()},
		Models:         []catalogStatus{},
	}
	lib := b.library.snapshot(false)
	c.Library = &lib
	served := s.servedModels()
	unloading, unloadingModel := s.unloadingNow()
	paused := s.pausedForDownload()
	if s.adopted {
		// Just what it lists: the bridge can't switch a Splash it didn't start.
		for _, m := range served {
			c.Current = m.ID
			c.Models = append(c.Models, servingStatus(catalogStatus{ID: m.ID, Name: displayName(m.ID), Current: true, Installed: true}, m))
			break
		}
		return c
	}
	for _, m := range catalogModels {
		// The variant this Mac fits; another only while it's current, or downloaded but too big
		// for this Mac (shown as that, not as broken).
		fits, _ := fitsMemory(m)
		if o := offered(m); (o == nil || o.ID != m.ID) && m.ID != st.Model && (fits || !s.downloaded(m)) {
			continue
		}
		e := catalogStatus{ID: m.ID, Name: m.Name, Variant: m.Variant, Current: m.ID == st.Model, DownloadBytes: m.DownloadBytes, MinMemoryGB: m.MinMemory}
		if n := s.downloadSize(m); n > 0 {
			e.DownloadBytes = n
		}
		supported, why := s.supported(m)
		e.Installed = supported && s.installed(m)
		job := s.downloads.job(m.ID)
		switch {
		case s.waitsForInstall(m.ID):
			// Downloaded once Splash is installed or updated: install.go.
			e.State, e.Message = modelDownloading, "Updating Splash…"
			if bin, _, _ := s.where(); bin == "" {
				e.Message = "Installing Splash…"
			}
		case !supported:
			e.State, e.Message = modelUnsupported, why
			e.UpdateSplash = fits && brewPath() != ""
			if f := s.downloads.failure(m.ID); f != "" && fits {
				e.Message = f // an update that didn't help, or didn't work
			}
		case e.Current && st.State == splashReady:
			e.State = modelServing
			for _, sm := range served {
				if sm.ID == m.ID {
					e = servingStatus(e, sm)
				}
			}
		case e.Current && st.State == splashStarting:
			e.State = modelLoading
		case job != nil:
			e.State = modelDownloading
			if job.total > 0 {
				p := float64(job.done) / float64(job.total)
				e.Progress, e.BytesDone, e.BytesTotal = &p, job.done, job.total
			}
		case e.Current && st.State == splashFailed && e.Installed:
			e.State, e.Message = modelFailed, st.Message
		case e.Installed:
			e.State = modelInstalled
		default:
			e.State, e.Message = modelNotInstalled, s.downloads.failure(m.ID)
			if e.Message != "" {
				e.State = modelFailed
			}
			if bin, _, _ := s.where(); bin == "" {
				e.UpdateSplash = brewPath() != "" // no Splash yet: a download installs it first
			}
		}
		switch {
		case e.State == modelLoading && unloading:
			e.Phase, e.Message = "unloading", unloadingText(unloadingModel)
		case e.State == modelLoading:
			e.Phase, e.Message = "loading", "Loading "+m.Name+"…"
		case e.State == modelDownloading && m.ID == paused:
			e.Phase, e.Message = "preparing", "Preparing "+m.Name+"…"
			if st.Model != "" && st.Model != m.ID {
				e.Message = "Preparing " + m.Name + "… (" + displayName(st.Model) + " is paused)"
			}
		case e.Current && paused != "" && m.ID != paused && e.State == modelInstalled:
			e.Phase, e.Message = "paused", "Paused while "+displayName(paused)+" is prepared."
		case unloading && m.ID == unloadingModel && e.State == modelInstalled:
			e.Phase, e.Message = "unloading", unloadingText(m.ID)
		}
		c.Models = append(c.Models, e)
	}
	return c
}

func servingStatus(e catalogStatus, m model) catalogStatus {
	e.State = modelServing
	e.Vision, e.Tools, e.Thinking, e.ContextLength = m.Lantern.Vision, m.Lantern.Tools, m.Lantern.Thinking, m.Lantern.Context
	return e
}

// displayName is a model's name for people: the catalog's, else its repository's
// ("unsloth/Some-Model-GGUF:Q4" → "Some-Model").
func displayName(id string) string {
	if m := catalogEntry(id); m != nil {
		return m.Name
	}
	name := id
	if i := strings.LastIndex(name, "/"); i >= 0 {
		name = name[i+1:]
	}
	name, _, _ = strings.Cut(name, ":")
	return strings.TrimSuffix(name, "-GGUF")
}

// The catalog's routes, the same for devices and the admin socket: each answers with the
// catalog as it is after the change (202 while Splash switches or a download runs).

func readModelID(w http.ResponseWriter, r *http.Request) (string, bool) {
	var body struct {
		ID *string `json:"id"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 4096)).Decode(&body); err != nil || body.ID == nil {
		apiError(w, http.StatusBadRequest, `Send {"id": "<model id>"}.`)
		return "", false
	}
	return strings.TrimSpace(*body.ID), true
}

func writeCatalog(w http.ResponseWriter, status int, c catalog) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(c)
}

// selectModel switches Splash to the model asked for. allowNone (the admin socket) takes "" to
// stop serving.
func (b *bridge) selectModel(w http.ResponseWriter, r *http.Request, allowNone bool) {
	id, ok := readModelID(w, r)
	if !ok {
		return
	}
	if id == "" && !allowNone {
		apiError(w, http.StatusBadRequest, "Name the model to serve.")
		return
	}
	if b.splash.adopted {
		if served := b.splash.servedModels(); len(served) > 0 && served[0].ID == id {
			writeCatalog(w, http.StatusAccepted, b.catalog())
			return
		}
		apiErrorCode(w, http.StatusConflict, "cannot_switch", "This Mac's Splash wasn't started by Lantern, so its model can't be switched.", nil)
		return
	}
	if id != "" {
		m := resolveVariant(id)
		if m == nil {
			apiError(w, http.StatusNotFound, "This Mac doesn't serve "+id+".")
			return
		}
		if ok, why := b.splash.supported(*m); !ok {
			apiErrorCode(w, http.StatusConflict, "unsupported", m.Name+": "+why, nil)
			return
		}
		if !b.splash.installed(*m) {
			apiErrorCode(w, http.StatusConflict, "not_installed", m.Name+" isn't downloaded on "+b.name()+".", nil)
			return
		}
		id = m.ID
	}
	if err := b.splash.switchTo(id); err != nil {
		apiError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeCatalog(w, http.StatusAccepted, b.catalog())
}

// downloadModel queues a download. With "update_splash": true, a model this Splash can't serve
// (or any, with no Splash yet) waits for Splash to be installed or updated, and downloads after:
// one request, carried on by the bridge with the app closed.
func (b *bridge) downloadModel(w http.ResponseWriter, r *http.Request) {
	var body struct {
		ID           *string `json:"id"`
		UpdateSplash bool    `json:"update_splash"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 4096)).Decode(&body); err != nil || body.ID == nil {
		apiError(w, http.StatusBadRequest, `Send {"id": "<model id>"}.`)
		return
	}
	id := strings.TrimSpace(*body.ID)
	m := resolveVariant(id)
	switch {
	case id == "":
		apiError(w, http.StatusBadRequest, "Name the model to download.")
		return
	case b.splash.adopted:
		apiErrorCode(w, http.StatusConflict, "cannot_switch", "This Mac's Splash wasn't started by Lantern.", nil)
		return
	case m == nil:
		apiError(w, http.StatusNotFound, "This Mac doesn't serve "+id+".")
		return
	}
	if ok, why := fitsMemory(*m); !ok {
		apiErrorCode(w, http.StatusConflict, "unsupported", m.Name+": "+why, nil)
		return
	}
	supported, why := b.splash.supported(*m)
	if bin, _, _ := b.splash.where(); body.UpdateSplash && (!supported || bin == "") {
		if err := b.splash.downloadAfterInstall(*m); err != nil {
			apiErrorCode(w, http.StatusConflict, "no_homebrew", err.Error(), nil)
			return
		}
		writeCatalog(w, http.StatusAccepted, b.catalog())
		return
	}
	if !supported {
		apiErrorCode(w, http.StatusConflict, "unsupported", m.Name+": "+why, nil)
		return
	}
	if err := b.splash.download(*m); errors.Is(err, errNoInstaller) {
		apiErrorCode(w, http.StatusServiceUnavailable, "splash_missing", "Install Splash on "+b.name()+" first.", nil)
		return
	}
	writeCatalog(w, http.StatusAccepted, b.catalog())
}

func (b *bridge) cancelDownload(w http.ResponseWriter, r *http.Request) {
	id, ok := readModelID(w, r)
	if !ok {
		return
	}
	b.splash.cancelDownload(id)
	writeCatalog(w, http.StatusOK, b.catalog())
}
