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
	"os/exec"
	"sync"
	"syscall"
	"time"
)

// A small JSON-RPC client over stdio, for the library's helper, lantern-zim (library.go):
// newline-delimited JSON-RPC 2.0 with MCP's conventions (initialize, ping,
// notifications/cancelled), the bridge its only client. Calls run concurrently and are matched to their
// answers by id, which come back in any order. A call given up on (its context ended) is
// forgotten, its late answer dropped, and the server told with notifications/cancelled.
//
// Slow isn't dead: the server is killed only when nothing at all has come back for `silence`
// since a call was sent (a hung server). Calls given up on count too (a cancelled request gets
// no answer), so once half that time has passed in silence the client sends an MCP ping, which
// a busy server answers at once (its tools run on threads) and a hung one doesn't. It's sent
// only while answers are owed, so an idle library never wakes a sleeping drive. Stopping the
// server closes its stdin, on which it exits by itself; SIGTERM to its process group after 2 s,
// SIGKILL after 5.
type mcpClient struct {
	cmd     *exec.Cmd
	stdin   io.WriteCloser
	silence time.Duration

	wmu sync.Mutex // one message at a time on stdin

	mu        sync.Mutex
	nextID    int64
	pending   map[int64]chan rpcReply
	asked     time.Time // the first request sent since anything last came back; zero when none
	pinging   bool
	exitedErr error

	exited chan struct{} // closed once the process has exited and its stdout is read to the end
}

type rpcReply struct {
	Result json.RawMessage `json:"result"`
	Error  *rpcError       `json:"error"`
}

type rpcError struct {
	Code    int             `json:"code"`
	Message string          `json:"message"`
	Data    json.RawMessage `json:"data,omitempty"`
}

func (e *rpcError) Error() string { return fmt.Sprintf("%s (%d)", e.Message, e.Code) }

var errServerGone = errors.New("library search stopped")

// startMCP starts bin with args in a process group of its own, stderr to stderr.
func startMCP(bin string, args, env []string, stderr io.Writer, silence time.Duration) (*mcpClient, error) {
	cmd := exec.Command(bin, args...)
	cmd.Env = env
	cmd.Stderr = stderr
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	c := &mcpClient{cmd: cmd, stdin: stdin, silence: silence, pending: map[int64]chan rpcReply{}, exited: make(chan struct{})}
	go c.read(stdout)
	go c.watch()
	return c, nil
}

func (c *mcpClient) pid() int { return c.cmd.Process.Pid }

// read takes the server's messages until its stdout closes, then waits for it to exit.
func (c *mcpClient) read(stdout io.Reader) {
	r := bufio.NewReaderSize(stdout, 256<<10)
	for {
		line, err := r.ReadBytes('\n')
		if len(line) > 0 {
			c.handle(line)
		}
		if err != nil {
			break
		}
	}
	werr := c.cmd.Wait()
	c.mu.Lock()
	c.exitedErr = werr
	for id, ch := range c.pending {
		close(ch)
		delete(c.pending, id)
	}
	c.mu.Unlock()
	close(c.exited)
}

func (c *mcpClient) handle(line []byte) {
	var msg struct {
		ID     *json.RawMessage `json:"id"`
		Method string           `json:"method"`
		rpcReply
	}
	if json.Unmarshal(line, &msg) != nil {
		return // not ours to read (a stray print)
	}
	// It's alive: the silence counts again from here, if answers are still owed.
	defer func() {
		c.mu.Lock()
		c.asked = time.Time{}
		if len(c.pending) > 0 {
			c.asked = time.Now()
		}
		c.mu.Unlock()
	}()
	if msg.ID == nil {
		return // a notification (logging, progress)
	}
	if msg.Method != "" {
		// A request from the server: answer ping, refuse the rest (no roots, no sampling).
		reply := map[string]any{"jsonrpc": "2.0", "id": msg.ID}
		if msg.Method == "ping" {
			reply["result"] = map[string]any{}
		} else {
			reply["error"] = rpcError{Code: -32601, Message: "not supported"}
		}
		_ = c.send(reply)
		return
	}
	var id int64
	if json.Unmarshal(*msg.ID, &id) != nil {
		return
	}
	c.mu.Lock()
	ch, ok := c.pending[id]
	delete(c.pending, id)
	c.mu.Unlock()
	if ok {
		ch <- msg.rpcReply // buffered: never blocks
	}
}

// watch kills a server that has said nothing for `silence` while answers are owed.
func (c *mcpClient) watch() {
	tick := time.NewTicker(c.silence / 20)
	defer tick.Stop()
	for {
		select {
		case <-c.exited:
			return
		case <-tick.C:
		}
		c.mu.Lock()
		quiet := time.Duration(0)
		if !c.asked.IsZero() {
			quiet = time.Since(c.asked)
		}
		ping := quiet > c.silence/2 && !c.pinging
		if ping {
			c.pinging = true
		}
		c.mu.Unlock()
		if quiet > c.silence {
			log.Printf("library: the helper said nothing for %s with calls waiting: killing it", c.silence)
			_ = syscall.Kill(-c.pid(), syscall.SIGKILL)
			return
		}
		if ping {
			go func() {
				ctx, cancel := context.WithTimeout(context.Background(), c.silence)
				defer cancel()
				_, _ = c.call(ctx, "ping", nil)
				c.mu.Lock()
				c.pinging = false
				c.mu.Unlock()
			}()
		}
	}
}

func (c *mcpClient) send(msg any) error {
	data, err := json.Marshal(msg)
	if err != nil {
		return err
	}
	c.wmu.Lock()
	defer c.wmu.Unlock()
	_, err = c.stdin.Write(append(data, '\n'))
	return err
}

// call sends a request and waits for its answer, or for ctx to end.
func (c *mcpClient) call(ctx context.Context, method string, params any) (json.RawMessage, error) {
	ch := make(chan rpcReply, 1)
	c.mu.Lock()
	select {
	case <-c.exited:
		c.mu.Unlock()
		return nil, errServerGone
	default:
	}
	c.nextID++
	id := c.nextID
	c.pending[id] = ch
	if c.asked.IsZero() {
		c.asked = time.Now()
	}
	c.mu.Unlock()
	msg := map[string]any{"jsonrpc": "2.0", "id": id, "method": method}
	if params != nil {
		msg["params"] = params
	}
	if err := c.send(msg); err != nil {
		c.forget(id)
		return nil, errServerGone
	}
	select {
	case reply, ok := <-ch:
		if !ok {
			return nil, errServerGone
		}
		if reply.Error != nil {
			return nil, reply.Error
		}
		return reply.Result, nil
	case <-ctx.Done():
		if c.forget(id) {
			_ = c.notify("notifications/cancelled", map[string]any{"requestId": id, "reason": "timed out"})
		}
		return nil, ctx.Err()
	}
}

// forget drops a call's answer, if it hasn't come; it says whether it was still waiting.
func (c *mcpClient) forget(id int64) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	_, ok := c.pending[id]
	delete(c.pending, id)
	return ok
}

func (c *mcpClient) notify(method string, params any) error {
	msg := map[string]any{"jsonrpc": "2.0", "method": method}
	if params != nil {
		msg["params"] = params
	}
	return c.send(msg)
}

// stop closes stdin (the server exits by itself), then signals its group if it doesn't, and
// returns once it has exited.
func (c *mcpClient) stop() {
	_ = c.stdin.Close()
	for _, step := range []struct {
		wait time.Duration
		sig  syscall.Signal
	}{{2 * time.Second, syscall.SIGTERM}, {5 * time.Second, syscall.SIGKILL}, {30 * time.Second, 0}} {
		select {
		case <-c.exited:
			return
		case <-time.After(step.wait):
		}
		if step.sig != 0 {
			_ = syscall.Kill(-c.pid(), step.sig)
		}
	}
	log.Printf("library: the helper (pid %d) hasn't exited", c.pid())
}

// done is closed when the server has exited.
func (c *mcpClient) done() <-chan struct{} { return c.exited }

func (c *mcpClient) exitError() error {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.exitedErr
}
