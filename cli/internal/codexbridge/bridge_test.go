package codexbridge

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
)

func TestDesktopSettingsBridge(t *testing.T) {
	var input, gui bytes.Buffer
	b := bridge{input: &input, desktop: &gui, prefix: "mux-"}
	require.NoError(t, b.upstream(nil, []byte(`{"method":"thread/resume","id":3,"params":{"threadId":"abc"}}`)))
	require.NoError(t, b.downstream([]byte(`{"id":3,"result":{"thread":{"id":"abc","turns":["private"]},"model":"future","reasoningEffort":"high","serviceTier":"priority","sandbox":{"type":"workspaceWrite"},"approvalPolicy":"on-request"}}`)))
	require.Contains(t, string(b.settings["abc"]), "thread/settings/updated")
	require.NotContains(t, string(b.settings["abc"]), "private")
	b.peer = &peer{prefix: "mux-1/", out: make(chan []byte, 2)}
	require.NoError(t, b.upstream(b.peer, []byte(`{"method":"thread/settings/update","id":2,"params":{"threadId":"abc","effort":"low"}}`)))
	require.Contains(t, input.String(), "mux-1/2")
}

func TestBridgeRouting(t *testing.T) {
	var input, gui bytes.Buffer
	p := &peer{prefix: "mux-1/", out: make(chan []byte, 8)}
	b := bridge{input: &input, desktop: &gui, prefix: "mux-", peer: p, approvals: map[string][]byte{}}
	require.NoError(t, b.upstream(p, []byte(`{"id":4,"method":"thread/read","params":{"threadId":"id"}}`)))
	require.JSONEq(t, `{"id":"mux-1/4","method":"thread/read","params":{"threadId":"id"}}`, input.String())
	require.NoError(t, b.downstream([]byte(`{"id":4,"result":"gui"}`)))
	require.NoError(t, b.downstream([]byte(`{"id":"mux-1/4","result":"phone"}`)))
	require.NoError(t, b.downstream([]byte(`{"id":"mux-0/4","result":"stale"}`)))
	require.JSONEq(t, `{"id":4,"result":"gui"}`, gui.String())
	require.Len(t, p.out, 1)
	require.JSONEq(t, `{"id":4,"result":"phone"}`, string(<-p.out))
	require.Error(t, b.upstream(p, []byte(`{"id":5,"method":"thread/unsubscribe"}`)))
	for _, desktopFirst := range []bool{true, false} {
		input.Reset()
		msg := []byte(`{"id":8,"method":"item/commandExecution/requestApproval","params":{"threadId":"id"}}`)
		require.NoError(t, b.downstream(msg))
		require.Equal(t, msg, <-p.out)
		first, second := p, (*peer)(nil)
		if desktopFirst {
			first, second = second, first
		}
		require.NoError(t, b.upstream(first, []byte(`{"id":8,"result":{"decision":"decline"}}`)))
		require.NoError(t, b.upstream(second, []byte(`{"id":8,"result":{"decision":"accept"}}`)))
		require.JSONEq(t, `{"id":8,"result":{"decision":"decline"}}`, input.String())
		if desktopFirst {
			require.Contains(t, string(<-p.out), "approvalResolved")
		}
	}
}

// Opt in to running the actual Desktop CLI, with an isolated home and no model calls.
func TestInstalledCodexSharedStdio(t *testing.T) {
	cli := os.Getenv("MUXAGENT_TEST_CODEX")
	if cli == "" {
		t.Skip("requires installed Codex")
	}
	home := t.TempDir()
	require.NoError(t, os.Chmod(home, 0o700))
	t.Setenv("CODEX_HOME", home)
	t.Setenv("OPENAI_API_KEY", "")
	t.Setenv("CODEX_API_KEY", "")
	t.Setenv("CODEX_THREAD_ID", "")
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	defer cancel()
	args := []string{"-c", "features.code_mode_host=true", "app-server", "--analytics-default-enabled",
		"--plugin-mcp-launch-cwd", "test@bundled", "cua_repl", home,
		"--mcp-launch-cwd", "node_repl", cli, home}
	shared, err := classify(args)
	require.NoError(t, err)
	require.True(t, shared)
	server := exec.CommandContext(ctx, cli, args...)
	server.Dir = home
	in, err := server.StdinPipe()
	require.NoError(t, err)
	out, err := server.StdoutPipe()
	require.NoError(t, err)
	l, err := listen(home)
	require.NoError(t, err)
	defer l.Close()
	require.NoError(t, server.Start())
	defer func() { cancel(); _ = server.Wait() }()
	desktop, gui := net.Pipe()
	defer desktop.Close()
	defer gui.Close()
	deadline, _ := ctx.Deadline()
	require.NoError(t, desktop.SetDeadline(deadline))
	ready := make(chan struct{})
	go func() {
		_ = serve(ctx, l, in, out, gui, io.Discard, func(context.Context) { close(ready) })
	}()
	_, err = fmt.Fprintln(desktop, `{"id":1,"method":"initialize","params":{"clientInfo":{"name":"muxagent-test","version":"1"},"capabilities":{"experimentalApi":true}}}`)
	require.NoError(t, err)
	select {
	case <-ready:
	case <-ctx.Done():
		t.Fatal("Desktop initialization timed out")
	}
	_, err = fmt.Fprintln(desktop, `{"method":"initialized"}`)
	require.NoError(t, err)
	phone, err := dial(ctx, home)
	require.NoError(t, err)
	defer phone.Close()
	require.NoError(t, phone.SetDeadline(deadline))
	_, err = fmt.Fprintln(phone, `{"id":1,"method":"thread/loaded/list","params":{}}`)
	require.NoError(t, err)
	dec := json.NewDecoder(phone)
	for {
		var reply struct {
			ID     json.RawMessage
			Result json.RawMessage
		}
		require.NoError(t, dec.Decode(&reply))
		if string(reply.ID) == "1" {
			require.NotEmpty(t, reply.Result)
			break
		}
	}
}

func TestDesktopLaunchWithMCPDirectories(t *testing.T) {
	args := []string{"-c", "features.code_mode_host=true", "app-server", "--analytics-default-enabled",
		"-c", "features.prefer_mxc=true", "--plugin-mcp-launch-cwd", "plugin@bundled", "cua_repl", "C:/User Data",
		"--mcp-launch-cwd", "node_repl", "C:/Program Files/node.exe", "C:/User Data",
		"--mcp-launch-cwd", "artifact_session", "node.exe", "C:/User Data"}
	shared, err := classify(args)
	require.NoError(t, err)
	require.True(t, shared)
	for _, extra := range [][]string{{"proxy"}, {"daemon"}, {"--startup-oauth"}, {"--mcp-launch-cwd", "partial"}} {
		ok, err := classify(append(args, extra...))
		require.NoError(t, err)
		require.False(t, ok)
	}
	_, err = classify(append(args, "--listen", "unix://"))
	require.ErrorContains(t, err, "requires stdio")
}

func TestServerInvocation(t *testing.T) {
	for _, args := range [][]string{{"-c", "features.code_mode_host=true", "app-server", "--analytics-default-enabled", "-c", "features.statsig_gates=true"}, {"--enable", "respect_system_proxy", "--config=x=true", "app-server"}, {"app-server"}, {"app-server", "--stdio"}, {"app-server", "--listen", "stdio://"}} {
		shared, err := classify(args)
		require.NoError(t, err)
		require.True(t, shared)
	}
	for _, args := range [][]string{{"-c", "app-server", "exec-server"}, {"exec", "app-server"}, {"-c", "x=true", "app-server", "proxy"}, {"--version"}, {"app-server", "daemon"}, {"app-server", "generate-json-schema"}, {"app-server", "--print-startup-config"}, {"app-server", "--listen", "ws://localhost:1"}} {
		shared, _ := classify(args)
		require.False(t, shared)
	}
}

func TestRejectNetworkListenWithGlobalOptions(t *testing.T) {
	for _, args := range [][]string{{"-c", "x=true", "app-server", "--listen=ws://127.0.0.1:2345"}, {"--enable", "x", "app-server", "--listen", "ws://0.0.0.0:0"}} {
		_, err := classify(args)
		require.ErrorContains(t, err, "requires stdio")
	}
}

func TestLocalEndpoint(t *testing.T) {
	dir := t.TempDir()
	require.NoError(t, os.Chmod(dir, 0700))
	l, err := listen(dir)
	require.NoError(t, err)
	defer l.Close()
	require.NotContains(t, []string{"tcp", "tcp4", "tcp6", "udp", "udp4", "udp6"}, l.Addr().Network())
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	done := make(chan error, 1)
	go func() {
		c, e := l.Accept()
		if e == nil {
			defer c.Close()
			e = json.NewEncoder(c).Encode("local")
			if e == nil {
				var ack string
				e = json.NewDecoder(c).Decode(&ack)
			}
		}
		done <- e
	}()
	c, err := dial(ctx, dir)
	require.NoError(t, err)
	defer c.Close()
	c.SetDeadline(time.Now().Add(2 * time.Second))
	var value string
	require.NoError(t, json.NewDecoder(c).Decode(&value))
	require.Equal(t, "local", value)
	_, err = fmt.Fprintln(c, `"ack"`)
	require.NoError(t, err)
	require.NoError(t, <-done)
}

func TestPeerReplaysActiveTurn(t *testing.T) {
	a, b := net.Pipe()
	defer b.Close()
	b.SetDeadline(time.Now().Add(time.Second))
	br := bridge{active: map[string][]byte{"thread": []byte(`{"method":"turn/started"}`)}}
	go br.attach(a)
	var msg frame
	require.NoError(t, json.NewDecoder(b).Decode(&msg))
	require.Equal(t, "turn/started", msg.Method)
}

func TestBridgeReadyOnInitializeResult(t *testing.T) {
	var input, gui bytes.Buffer
	ready := make(chan struct{})
	b := bridge{input: &input, desktop: &gui, ready: ready, prefix: "mux-"}
	require.NoError(t, b.upstream(nil, []byte(`{"method":"initialize","id":1}`)))
	require.NoError(t, b.downstream([]byte(`{"id":2,"result":{}}`)))
	require.NoError(t, b.downstream([]byte(`{"id":1,"error":{"code":-1}}`)))
	require.NoError(t, b.downstream([]byte(`{"id":1,"result":{}}`)))
	select {
	case <-ready:
		t.Fatal("unrelated or failed RPC enabled sharing")
	default:
	}
	require.NoError(t, b.upstream(nil, []byte(`{"method":"initialize","id":"desktop"}`)))
	require.NoError(t, b.downstream([]byte(`{"id":"desktop","result":{"userAgent":"codex"}}`)))
	select {
	case <-ready:
	default:
		t.Fatal("waiting for optional initialized notification")
	}
	require.NoError(t, b.upstream(nil, []byte(`{"method":"initialized","params":{}}`)))
}

func TestSteerMirroredOnlyAfterSuccess(t *testing.T) {
	var input, gui bytes.Buffer
	p := &peer{out: make(chan []byte, 4)}
	b := bridge{prefix: "mux-", input: &input, desktop: &gui, peer: p}
	for _, id := range []int{5, 6} {
		require.NoError(t, b.upstream(nil, []byte(fmt.Sprintf(`{"method":"turn/steer","id":%d,"params":{"threadId":"s","input":[{"type":"text","text":"another message"}]}}`, id))))
	}
	require.Empty(t, p.out)
	require.NoError(t, b.downstream([]byte(`{"id":5,"error":{"code":-1}}`)))
	require.Empty(t, p.out)
	require.NoError(t, b.downstream([]byte(`{"id":6,"result":{"turnId":"t"}}`)))
	require.Len(t, p.out, 1)
	require.Contains(t, string(<-p.out), "another message")
	require.Empty(t, b.steers)
	require.NotContains(t, gui.String(), "another message")
}
