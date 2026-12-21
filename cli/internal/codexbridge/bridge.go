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
	valid := p == nil || b.peer == p
	response := f.Method == "" && f.ID != nil
	if response && valid {
		key := string(f.ID)
		var pending []byte
		pending, valid = b.approvals[key]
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
		case "thread/read", "thread/list", "thread/loaded/list", "thread/turns/list", "thread/start", "thread/resume", "model/list", "turn/start", "turn/interrupt":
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
	return method == "item/commandExecution/requestApproval" || method == "item/fileChange/requestApproval"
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

func serve(ctx context.Context, l net.Listener, input io.WriteCloser, output io.Reader, guiIn io.Reader, guiOut io.Writer) error {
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
	go func() {
		var once sync.Once
		stop <- scan(guiIn, func(line []byte) error {
			if err := b.upstream(nil, line); err != nil {
				return err
			}
			var f frame
			if json.Unmarshal(line, &f) == nil && f.Method == "initialized" {
				once.Do(func() { close(ready) })
			}
			return nil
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

func Run(ctx context.Context, cli string, args []string) error {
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
	for i, arg := range args {
		if len(args) > 0 && args[0] == "app-server" && ((arg == "--listen" && (i+1 == len(args) || args[i+1] != "stdio://")) || (strings.HasPrefix(arg, "--listen=") && arg != "--listen=stdio://")) {
			return errors.New("shared Codex requires stdio")
		}
	}
	if !isServer(args) {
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
	err = serve(ctx, l, input, output, os.Stdin, os.Stdout)
	timer := time.AfterFunc(3*time.Second, func() { _ = cmd.Process.Kill() })
	defer timer.Stop()
	wait := cmd.Wait()
	if err != nil {
		return err
	}
	return wait
}

func isServer(args []string) bool {
	if len(args) == 0 || args[0] != "app-server" {
		return false
	}
	for i, arg := range args {
		switch arg {
		case "generate-json-schema", "generate-ts", "proxy", "daemon", "--help", "-h", "--print-startup-config":
			return false
		case "--listen":
			if i+1 >= len(args) || args[i+1] != "stdio://" {
				return false
			}
		}
		if strings.HasPrefix(arg, "--listen=") && arg != "--listen=stdio://" {
			return false
		}
	}
	return true
}
