// Package codexbridge shares the desktop's existing stdio JSON-RPC connection.
// The GUI owns initialization and process lifetime. No IP listener is used.
package codexbridge

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
)

const RealCLI = "MUXAGENT_DESKTOP_REAL_CLI"
const maxFrame = 64 << 20

func directory() (string, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(home, ".muxagent", "codex-ipc"), nil
}

func Dial(ctx context.Context) (net.Conn, error) {
	d, err := directory()
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(ctx, 300*time.Millisecond)
	defer cancel()
	return dial(ctx, d)
}

type peer struct {
	net.Conn
	prefix string
	out    chan []byte
}
type bridge struct {
	writeMu   sync.Mutex
	mu        sync.Mutex
	input     io.Writer
	desktop   io.Writer
	prefix    string
	peer      *peer
	active    map[string][]byte
	approvals map[string][]byte
	ready     chan struct{}
	initID    string
	opening   map[string]bool
	steers    map[string]steerInput
	settings  map[string][]byte
}

type frame struct {
	Method string
	ID     json.RawMessage
	Params struct {
		ThreadID string
		Turn     struct{ ID string }
		TurnID   string
	}
}

func scan(r io.Reader, fn func([]byte) error) error {
	s := bufio.NewScanner(r)
	s.Buffer(make([]byte, 65536), maxFrame)
	for s.Scan() {
		line := append([]byte(nil), s.Bytes()...)
		if err := fn(append(line, '\n')); err != nil {
			return err
		}
	}
	return s.Err()
}

func replaceID(line, id []byte) ([]byte, error) {
	var obj map[string]json.RawMessage
	if err := json.Unmarshal(line, &obj); err != nil {
		return nil, err
	}
	obj["id"] = id
	data, err := json.Marshal(obj)
	return append(data, '\n'), err
}

func (b *bridge) send(line []byte) {
	if p := b.peer; p != nil {
		select {
		case p.out <- line:
		default:
			p.Close()
			b.peer = nil
		}
	}
}

// Remap only MuxAgent requests. Server requests retain their original IDs;
// the first approval response wins even when both UIs answer together.
func (b *bridge) upstream(p *peer, line []byte) error {
	var f frame
	if err := json.Unmarshal(line, &f); err != nil {
		return err
	}
	b.writeMu.Lock()
	defer b.writeMu.Unlock()
	b.mu.Lock()
	if p == nil && f.Method == "initialize" && f.ID != nil {
		b.initID = string(f.ID)
	}
	if p == nil && f.Method == "turn/steer" && f.ID != nil {
		b.rememberSteer(string(f.ID), line)
	}
	if p == nil && f.ID != nil && (f.Method == "thread/start" || f.Method == "thread/resume") {
		if b.opening == nil {
			b.opening = map[string]bool{}
		}
		b.opening[string(f.ID)] = true
	}
	valid := p == nil || b.peer == p
	response := f.Method == "" && f.ID != nil
	if response && valid {
		key := string(f.ID)
		var pending []byte
		pending, valid = b.approvals[key]
		if valid && p != nil {
			var pendingFrame frame
			if json.Unmarshal(pending, &pendingFrame) != nil || !isApproval(pendingFrame.Method) {
				b.mu.Unlock()
				return errors.New("unexpected shared reply")
			}
		}
		if valid && p == nil {
			var req frame
			if json.Unmarshal(pending, &req) == nil && isApproval(req.Method) {
				requestID := key
				if strings.HasPrefix(key, "\"") {
					_ = json.Unmarshal(f.ID, &requestID)
				}
				notification, _ := json.Marshal(map[string]any{"method": "muxagent/approvalResolved", "params": map[string]string{"requestId": requestID}})
				b.send(append(notification, '\n'))
			}
		}
		delete(b.approvals, key)
	}
	b.mu.Unlock()
	if !valid {
		return nil
	}
	if !response && p != nil {
		switch f.Method {
		case "thread/settings/update", "thread/archive", "thread/read", "thread/list", "thread/loaded/list", "thread/turns/list", "thread/start", "thread/resume", "model/list", "turn/start", "turn/interrupt", "turn/steer":
		default:
			return errors.New("unexpected shared RPC")
		}
		if _, err := strconv.ParseInt(string(f.ID), 10, 64); err != nil {
			return err
		}
		id, _ := json.Marshal(p.prefix + string(f.ID))
		var err error
		if line, err = replaceID(line, id); err != nil {
			return err
		}
	}
	_, err := b.input.Write(line)
	return err
}

func (b *bridge) downstream(line []byte) error {
	var f frame
	if err := json.Unmarshal(line, &f); err != nil {
		return err
	}
	b.mu.Lock()
	if f.Method == "" && f.ID != nil {
		b.acknowledgeSteer(string(f.ID), line)
		if b.opening[string(f.ID)] {
			delete(b.opening, string(f.ID))
			b.opened(line)
		}
		// Some desktop clients omit the optional initialized notification.
		// Match the actual server success, never an unrelated RPC or error.
		if b.initID == string(f.ID) {
			b.initID = ""
			var reply struct{ Result json.RawMessage }
			if b.ready != nil && json.Unmarshal(line, &reply) == nil && reply.Result != nil {
				close(b.ready)
				b.ready = nil
			}
		}
		var key string
		if json.Unmarshal(f.ID, &key) == nil && strings.HasPrefix(key, b.prefix) {
			defer b.mu.Unlock()
			if p := b.peer; p != nil && strings.HasPrefix(key, p.prefix) {
				raw, err := replaceID(line, []byte(strings.TrimPrefix(key, p.prefix)))
				if err != nil {
					return err
				}
				b.send(raw)
			}
			return nil
		}
	} else {
		if f.ID != nil {
			b.approvals[string(f.ID)] = line
		}
		switch f.Method {
		case "serverRequest/resolved":
			var resolved struct {
				Params struct{ RequestID json.RawMessage }
			}
			if json.Unmarshal(line, &resolved) == nil {
				delete(b.approvals, string(resolved.Params.RequestID))
			}
		case "thread/settings/updated":
			b.rememberSettings(f.Params.ThreadID, line)
		case "thread/archived", "thread/closed":
			delete(b.settings, f.Params.ThreadID)
		case "turn/started":
			b.active[f.Params.ThreadID] = line
		case "turn/completed":
			delete(b.active, f.Params.ThreadID)
		}
		if f.ID == nil || isApproval(f.Method) {
			b.send(line)
		}
	}
	b.mu.Unlock()
	_, err := b.desktop.Write(line)
	return err
}
func isApproval(method string) bool {
	switch method {
	case "item/commandExecution/requestApproval", "item/fileChange/requestApproval", "item/tool/requestUserInput", "item/permissions/requestApproval", "mcpServer/elicitation/request", "applyPatchApproval", "execCommandApproval":
		return true
	}
	return false
}

func (b *bridge) attach(conn net.Conn) {
	defer conn.Close()
	p := &peer{Conn: conn, prefix: b.prefix + uuid.NewString() + "/", out: make(chan []byte, 256)}
	b.mu.Lock()
	if b.peer != nil {
		b.mu.Unlock()
		return
	}
	b.peer = p
	for _, line := range b.settings {
		b.send(line)
	}
	for _, line := range b.active {
		b.send(line)
	}
	for _, line := range b.approvals {
		var f frame
		if json.Unmarshal(line, &f) == nil && isApproval(f.Method) {
			b.send(line)
		}
	}
	b.mu.Unlock()
	done := make(chan struct{})
	defer func() {
		b.mu.Lock()
		if b.peer == p {
			b.peer = nil
		}
		b.mu.Unlock()
		close(done)
	}()
	go func() {
		defer p.Close()
		for {
			select {
			case <-done:
				return
			case line := <-p.out:
				p.SetWriteDeadline(time.Now().Add(10 * time.Second))
				if _, err := p.Write(line); err != nil {
					return
				}
			}
		}
	}()
	_ = scan(conn, func(line []byte) error { return b.upstream(p, line) })
}

func serve(ctx context.Context, l net.Listener, input io.WriteCloser, output io.Reader, guiIn io.Reader, guiOut io.Writer, onReady func(context.Context)) error {
	defer l.Close()
	defer input.Close()
	b := &bridge{input: input, desktop: guiOut, prefix: "mux-" + uuid.NewString() + "/", active: map[string][]byte{}, approvals: map[string][]byte{}}
	defer func() {
		b.mu.Lock()
		if b.peer != nil {
			b.peer.Close()
		}
		b.mu.Unlock()
	}()
	stop := make(chan error, 2)
	ready := make(chan struct{})
	b.ready = ready
	go func() {
		stop <- scan(guiIn, func(line []byte) error {
			return b.upstream(nil, line)
		})
	}()
	go func() { stop <- scan(output, b.downstream) }()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case err := <-stop:
		return err
	case <-ready:
	}
	if onReady != nil {
		watchCtx, cancel := context.WithCancel(ctx)
		defer cancel()
		go onReady(watchCtx)
	}
	go func() {
		for {
			conn, err := l.Accept()
			if err != nil {
				return
			}
			go b.attach(conn)
		}
	}()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case err := <-stop:
		return err
	}
}

func Run(ctx context.Context, cli string, args []string, onReady func(context.Context)) error {
	if !filepath.IsAbs(cli) {
		return errors.New("expected absolute path to Codex CLI")
	}
	self, _ := os.Executable()
	a, err := os.Stat(cli)
	if err != nil {
		return err
	}
	if me, e := os.Stat(self); e == nil && os.SameFile(a, me) {
		return errors.New("recursive Codex wrapper")
	}
	os.Unsetenv(RealCLI)
	os.Unsetenv("CODEX_CLI_PATH")
	cmd := exec.CommandContext(ctx, cli, args...)
	cmd.Stderr = os.Stderr
	shared, err := classify(args)
	if err != nil {
		return err
	}
	if !shared {
		cmd.Stdin, cmd.Stdout = os.Stdin, os.Stdout
		return cmd.Run()
	}
	dir, err := directory()
	if err != nil {
		return err
	}
	l, err := listen(dir)
	if err != nil {
		fmt.Fprintln(os.Stderr, "MuxAgent shared Codex unavailable:", err)
		cmd.Stdin, cmd.Stdout = os.Stdin, os.Stdout
		return cmd.Run()
	}
	defer l.Close()
	input, err := cmd.StdinPipe()
	if err != nil {
		return err
	}
	output, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	if err = cmd.Start(); err != nil {
		return err
	}
	err = serve(ctx, l, input, output, os.Stdin, os.Stdout, onReady)
	timer := time.AfterFunc(3*time.Second, func() { _ = cmd.Process.Kill() })
	defer timer.Stop()
	wait := cmd.Wait()
	if err != nil {
		return err
	}
	return wait
}

// Desktop can place global Codex options on either side of app-server.
// Consume option values so a prompt or config value cannot select a command.
func classify(args []string) (bool, error) {
	server := false
	for i := 0; i < len(args); i++ {
		arg := args[i]
		switch arg {
		case "--plugin-mcp-launch-cwd", "--mcp-launch-cwd":
			// Desktop supplies (plugin, server, cwd) or (server, executable,
			// cwd), sometimes repeatedly. None of these is a subcommand.
			if !server || i+3 >= len(args) {
				return false, nil
			}
			i += 3
		case "-c", "--config", "--enable", "--disable", "-C", "--cd", "--profile", "-p", "--log-dir", "--startup-client-info", "--cloud-skills-snapshot", "--code-mode-host", "--forced-login-method":
			i++
		case "--listen":
			if server && (i+1 >= len(args) || args[i+1] != "stdio://") {
				return false, errors.New("shared Codex requires stdio")
			}
			i++
		case "--", "--help", "-h", "--version", "-V", "--print-startup-config", "--startup-oauth", "--startup-sign-out":
			return false, nil
		default:
			if strings.HasPrefix(arg, "-") {
				if server && strings.HasPrefix(arg, "--listen=") && arg != "--listen=stdio://" {
					return false, errors.New("shared Codex requires stdio")
				}
				continue
			}
			if server || arg != "app-server" {
				return false, nil
			}
			server = true
		}
	}
	return server, nil
}
