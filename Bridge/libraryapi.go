// SPDX-License-Identifier: GPL-3.0-or-later

package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"
	"time"
)

// The library's two calls, which the device's tools (search_library, read_article) map onto
// (README: "The library"):
//
//	POST /lantern/v1/library/search  {query, limit?: 5, excerpt?: 500}
//	                                 → {results: [{id, title, source, excerpt}], searched}
//	POST /lantern/v1/library/read    {id, section?, length?: 8000}
//	                                 → {id, title, source, text, sections, total?}
//
// Each is one call to the helper (lantern-zim), which ranks, deduplicates and turns articles into
// text; a stopped helper is started first (library.go: acquire). The bridge gives a search 6 s and a read 10 s (past it: 504, the helper left alone), and
// words what goes wrong as sentences, which the app tells the model as they are.
const (
	searchDeadline = 6 * time.Second
	readDeadline   = 10 * time.Second
)

// A library call that didn't work, as the API answers it.
type libraryError struct {
	status   int
	code     string
	message  string
	sections []string // a section not found: the ones there are
}

func (e *libraryError) Error() string { return e.message }

func libraryNotFound(message string) *libraryError {
	return &libraryError{status: http.StatusNotFound, code: "not_found", message: message}
}

var errLibrarySlow = &libraryError{status: http.StatusGatewayTimeout, code: "library_slow", message: "The library took too long to answer."}

func libraryUnavailable(message string) *libraryError {
	return &libraryError{status: http.StatusServiceUnavailable, code: "library_unavailable", message: message}
}

// helperError is a failed helper call as the API answers it.
func helperError(err error) *libraryError {
	var rerr *rpcError
	switch {
	case errors.Is(err, context.DeadlineExceeded):
		return errLibrarySlow
	case errors.As(err, &rerr) && (rerr.Code == zimNotFound || rerr.Code == zimNotText):
		return libraryNotFound(sentence(rerr.Message, "That isn't in the library."))
	case errors.As(err, &rerr) && rerr.Code == zimNotOpen:
		return libraryUnavailable("The library is starting.")
	case errors.As(err, &rerr):
		return &libraryError{status: http.StatusBadGateway, code: "library_error", message: "The library couldn't answer: " + sentence(rerr.Message, "an error.")}
	default: // the helper went: it's started again
		return libraryUnavailable("Library search stopped. It's starting again; try again in a moment.")
	}
}

// sentence is s ending in a full stop, or otherwise when s is empty.
func sentence(s, otherwise string) string {
	s = strings.TrimSpace(s)
	if s == "" {
		return otherwise
	}
	if !strings.HasSuffix(s, ".") && !strings.HasSuffix(s, "?") && !strings.HasSuffix(s, "!") {
		s += "."
	}
	return s
}

type searchHit struct {
	ID      string `json:"id"`
	Title   string `json:"title"`
	Source  string `json:"source"`
	Excerpt string `json:"excerpt"`
}

type searchResult struct {
	Results  []searchHit `json:"results"`
	Searched int         `json:"searched"`           // the archives searched
	Passages bool        `json:"passages,omitempty"` // the excerpts are the passages that answer the question
}

// search runs the helper's "search", or its "passages" when asked for a length: the few articles
// that answer the question, each with its most telling parts, that many characters together.
func (l *library) search(ctx context.Context, query, question string, limit, excerpt, length int) (*searchResult, *libraryError) {
	c, done, lerr := l.acquire(ctx)
	if lerr != nil {
		return nil, lerr
	}
	defer done()
	ctx, cancel := context.WithTimeout(ctx, searchDeadline)
	defer cancel()
	method, params := "search", map[string]any{"query": query, "limit": limit, "excerpt": excerpt}
	if length > 0 {
		method, params = "passages", map[string]any{"query": query, "question": question, "length": length}
	}
	raw, err := c.call(ctx, method, params)
	if err != nil {
		return nil, helperError(err)
	}
	res := &searchResult{}
	if err := json.Unmarshal(raw, res); err != nil {
		return nil, &libraryError{status: http.StatusBadGateway, code: "library_error", message: "The library's answer couldn't be read."}
	}
	if res.Results == nil {
		res.Results = []searchHit{}
	}
	res.Passages = length > 0
	return res, nil
}

type readResult struct {
	ID       string   `json:"id"`
	Title    string   `json:"title"`
	Source   string   `json:"source"`
	Text     string   `json:"text"`
	Sections []string `json:"sections"`
	Total    int      `json:"total,omitempty"` // the article's (or section's) length, when cut
}

func (l *library) read(ctx context.Context, id, section string, length int) (*readResult, *libraryError) {
	source, path, _ := strings.Cut(id, "/")
	if source == "" || path == "" || strings.HasPrefix(path, "/") || strings.Contains("/"+path+"/", "/../") {
		return nil, libraryNotFound("There's no article “" + id + "” in the library.")
	}
	c, done, lerr := l.acquire(ctx)
	if lerr != nil {
		return nil, lerr
	}
	defer done()
	ctx, cancel := context.WithTimeout(ctx, readDeadline)
	defer cancel()
	params := map[string]any{"id": id, "length": length}
	if section != "" {
		params["section"] = section
	}
	raw, err := c.call(ctx, "read", params)
	if err != nil {
		return nil, helperError(err)
	}
	var r struct {
		readResult
		SectionFound *bool `json:"section_found"`
	}
	if err := json.Unmarshal(raw, &r); err != nil {
		return nil, &libraryError{status: http.StatusBadGateway, code: "library_error", message: "The library's answer couldn't be read."}
	}
	if r.Sections == nil {
		r.Sections = []string{}
	}
	if section != "" && r.SectionFound != nil && !*r.SectionFound {
		// The helper gives the opening instead; the app asks the model to pick from the list.
		return nil, &libraryError{status: http.StatusNotFound, code: "not_found", sections: r.Sections,
			message: "“" + r.Title + "” has no section “" + section + "”."}
	}
	return &r.readResult, nil
}

// --- The handlers, for devices and the admin socket ---

func writeLibraryError(w http.ResponseWriter, e *libraryError) {
	body := map[string]any{"message": e.message, "code": e.code}
	if e.sections != nil {
		body["sections"] = e.sections
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(e.status)
	_ = json.NewEncoder(w).Encode(map[string]any{"error": body})
}

func clamp(v, def, lo, hi int) int {
	if v <= 0 {
		return def
	}
	return max(lo, min(v, hi))
}

func (b *bridge) librarySearch(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Query    string `json:"query"`
		Limit    int    `json:"limit"`
		Excerpt  int    `json:"excerpt"`
		Question string `json:"question"` // what the person asked, to pick passages for
		Length   int    `json:"length"`   // the passages' characters; 0 for plain results
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 64<<10)).Decode(&body); err != nil || strings.TrimSpace(body.Query) == "" {
		apiErrorCode(w, http.StatusBadRequest, "bad_request", "A search needs a query.", nil)
		return
	}
	res, lerr := b.library.search(r.Context(), strings.TrimSpace(body.Query), body.Question,
		clamp(body.Limit, 5, 1, 20), clamp(body.Excerpt, 500, 50, 2000), clamp(body.Length, 0, 300, 20000))
	if lerr != nil {
		writeLibraryError(w, lerr)
		return
	}
	writeJSON(w, res)
}

func (b *bridge) libraryRead(w http.ResponseWriter, r *http.Request) {
	var body struct {
		ID      string `json:"id"`
		Section string `json:"section"`
		Length  int    `json:"length"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 64<<10)).Decode(&body); err != nil || strings.TrimSpace(body.ID) == "" {
		apiErrorCode(w, http.StatusBadRequest, "bad_request", "A read needs an article's id.", nil)
		return
	}
	res, lerr := b.library.read(r.Context(), strings.TrimSpace(body.ID), strings.TrimSpace(body.Section), clamp(body.Length, 8000, 200, 50000))
	if lerr != nil {
		writeLibraryError(w, lerr)
		return
	}
	writeJSON(w, res)
}

func (b *bridge) libraryFolder(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Path *string `json:"path"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 64<<10)).Decode(&body); err != nil || body.Path == nil {
		apiErrorCode(w, http.StatusBadRequest, "bad_request", "Say which folder: {\"path\": …}.", nil)
		return
	}
	if err := b.library.setFolder(strings.TrimSpace(*body.Path)); err != nil {
		apiErrorCode(w, http.StatusBadRequest, "bad_folder", err.Error(), nil)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusAccepted)
	_ = json.NewEncoder(w).Encode(b.library.snapshot(true))
}
