package acp

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"

	p "github.com/LaLanMo/muxagent/cli/internal/acpprotocol"
	"github.com/LaLanMo/muxagent/cli/internal/appwire"
	"github.com/LaLanMo/muxagent/cli/internal/domain"
)

type object = map[string]any
type Codex struct {
	*Client
	shared          bool
	retired         bool
	opening         int
	desktopMeta     map[string]threadData
	desktopSettings map[string]threadSettings
	catalog         modelCatalog
	mu              sync.Mutex
	sessions        map[string]codexSettings
	turns           map[string]*activeTurn
	stored          func(string) []p.SessionConfigOption
}

func codexHome(env map[string]string) string {
	home := first(env["CODEX_HOME"], os.Getenv("CODEX_HOME"))
	if home == "" {
		if dir, err := os.UserHomeDir(); err == nil {
			home = filepath.Join(dir, ".codex")
		}
	}
	return home
}

// The desktop and PATH installations can use different catalog schemas.
// Match the producer of the active cache before falling back to PATH.
func CodexCommands(ctx context.Context, env map[string]string) []string {
	var paths []string
	if path, err := exec.LookPath("codex"); err == nil && filepath.IsAbs(path) {
		paths = append(paths, path)
	}
	if runtime.GOOS != "darwin" {
		return paths
	}
	for _, path := range []string{"/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex", "/Applications/Codex.app/Contents/Resources/codex"} {
		if fi, err := os.Stat(path); err == nil && fi.Mode().IsRegular() && fi.Mode()&0111 != 0 && (len(paths) == 0 || path != paths[0]) {
			paths = append(paths, path)
		}
	}
	if len(paths) < 2 {
		return paths
	}
	var cache struct {
		Version string `json:"client_version"`
	}
	raw, _ := os.ReadFile(filepath.Join(codexHome(env), "models_cache.json"))
	if json.Unmarshal(raw, &cache) != nil || cache.Version == "" {
		return paths
	}
	ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	for i, path := range paths {
		cmd := exec.CommandContext(ctx, path, "--version")
		cmd.Env = buildEnv(cmd.Environ(), env)
		out, err := cmd.Output()
		if err == nil && strings.SplitN(strings.TrimPrefix(strings.TrimSpace(string(out)), "codex-cli "), "-", 2)[0] == cache.Version {
			paths[0], paths[i] = paths[i], paths[0]
			break
		}
	}
	return paths
}

func NewCodex(cfg Config, stored func(string) []p.SessionConfigOption) *Codex {
	c := &Codex{Client: NewClient(cfg), sessions: map[string]codexSettings{}, turns: map[string]*activeTurn{}, stored: stored}
	c.catalog.home = codexHome(cfg.Env)
	c.catalog.list = func(ctx context.Context, cursor string) (json.RawMessage, error) {
		params := object{"includeHidden": false, "limit": 100}
		if cursor != "" {
			params["cursor"] = cursor
		}
		return c.transport.Call(ctx, "model/list", params)
	}
	return c
}

// Probe the installed executable, not a version table. Older servers can
// silently ignore unknown overrides, including an explicit Fast opt-out.
func (c *Codex) Start(ctx context.Context) error {
	ctx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()
	dir, err := os.MkdirTemp("", "muxagent-schema-*")
	if err != nil {
		return err
	}
	defer os.RemoveAll(dir)
	cmd := exec.CommandContext(ctx, c.cfg.Command, "app-server", "generate-json-schema", "--out", dir)
	cmd.Env = buildEnv(cmd.Environ(), c.cfg.Env)
	if err = cmd.Run(); err != nil {
		return err
	}
	data, err := os.ReadFile(filepath.Join(dir, "v2", "TurnStartParams.json"))
	var schema struct{ Properties map[string]json.RawMessage }
	if err != nil || json.Unmarshal(data, &schema) != nil || schema.Properties["serviceTierForTurn"] == nil {
		return errors.New("missing per-turn service tier support")
	}
	c.transport = NewTransport(c.cfg.Command, []string{"app-server", "-c", "thread_unload_delay_secs=0"}, c.cfg.CWD, c.cfg.Env)
	c.transport.maxFrame = 64 << 20
	if err = c.transport.Start(ctx); err != nil {
		return err
	}
	_, err = c.transport.Call(ctx, "initialize", object{"clientInfo": object{"name": "muxagent", "version": "1.0.0"}, "capabilities": object{"experimentalApi": true}})
	if err == nil {
		err = c.transport.Notify("initialized", object{})
	}
	if err != nil {
		c.transport.Stop()
		return err
	}
	c.listen()
	return nil
}

// StartShared attaches to the already initialized desktop connection. The
// wrapper relays only our responses and duplicates live notifications.
func (c *Codex) StartShared(ctx context.Context, conn net.Conn) error {
	c.shared = true
	c.desktopMeta = make(map[string]threadData)
	t := NewTransport("", nil, "", nil)
	t.stdin, t.stdout = conn, conn
	t.sharedHandler = func(msg *IncomingMessage) {
		if msg.IsRequest() {
			c.request(msg)
		} else {
			c.notification(&Notification{Method: msg.Method, Params: msg.Params})
		}
	}
	t.maxFrame = 64 << 20
	c.transport = t
	go func() {
		t.readLoop()
		conn.Close()
		t.markExited(errors.New("desktop connection closed"))
	}()
	ctx, cancel := context.WithTimeout(ctx, 4*time.Second)
	defer cancel()
	if _, err := t.Call(ctx, "thread/loaded/list", object{}); err != nil {
		conn.Close()
		return err
	}
	c.listen()
	return nil
}

func (c *Codex) Shared() bool { return c.shared }
func (c *Codex) CanAttach() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return !c.shared && !c.retired && c.opening == 0 && len(c.turns) == 0
}

// HandOffToDesktop reserves the idle runtime before Stop. A caller that
// already obtained the old client cannot start a turn after this check.
func (c *Codex) HandOffToDesktop(desktop *Codex) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.shared || c.retired || c.opening != 0 || len(c.turns) != 0 || !desktop.shared {
		return false
	}
	desktop.mu.Lock()
	defer desktop.mu.Unlock()
	for id, s := range c.sessions {
		// A cached subscription belongs to the old server, not to Desktop.
		s.needsResume = true
		if settings, ok := desktop.desktopSettings[id]; ok {
			settings.apply(&s)
			delete(desktop.desktopSettings, id)
		}
		desktop.sessions[id] = s
	}
	c.retired = true
	return true
}

func (c *Codex) listen() {
	c.loopsWG.Add(2)
	go func() {
		defer c.loopsWG.Done()
		for n := range c.transport.Notifications() {
			c.notification(n)
		}
	}()
	go func() {
		defer c.loopsWG.Done()
		for req := range c.transport.Requests() {
			c.request(req)
		}
	}()
	go func() { c.loopsWG.Wait(); c.closeEvents() }()
}

type threadData struct {
	ID, CWD, Preview, Name, Model, ReasoningEffort, HistoryMode string
	CreatedAt, UpdatedAt                                        int64
	Turns                                                       []nativeTurn
}

func (t threadData) creationTime() time.Time {
	if t.CreatedAt <= 0 {
		return time.Time{}
	}
	return time.Unix(t.CreatedAt, 0).UTC()
}

type threadResult struct {
	Thread                                     threadData
	Model, ReasoningEffort, ServiceTier        string
	TurnsBackwardsCursor, ItemsBackwardsCursor string
}

func preset(mode string) (string, string, string) {
	switch mode {
	case "auto":
		return "workspace-write", "workspaceWrite", "on-request"
	case "full-access":
		return "danger-full-access", "dangerFullAccess", "never"
	default:
		return "read-only", "readOnly", "on-request"
	}
}

func (c *Codex) open(ctx context.Context, id, cwd, mode, model string, includeTurns bool, prefs *appwire.CodexPreferences) (threadResult, []p.SessionConfigOption, error) {
	var r threadResult
	c.mu.Lock()
	if c.retired {
		c.mu.Unlock()
		return r, nil, errors.New("transport stopped: switched to Codex Desktop")
	}
	c.opening++
	c.mu.Unlock()
	defer func() { c.mu.Lock(); c.opening--; c.mu.Unlock() }()
	resolved, err := expandAndValidateCWD(cwd)
	if err != nil {
		return r, nil, err
	}
	cwd = resolved
	if id != "" {
		c.mu.Lock()
		existing, loaded := c.sessions[id]
		c.mu.Unlock()
		if loaded && mode == "" {
			mode = existing.mode
		}
	}
	if !domain.IsNonDefaultMode(mode) {
		mode = "read-only"
	}
	s := codexSettings{cwd: cwd, needsResume: id != ""}
	if err := s.set("mode", mode); err != nil {
		return r, nil, err
	}
	s.models, s.cached = c.catalog.read(ctx, false)
	sandbox, _, approval := preset(mode)
	params := object{"sandbox": sandbox, "approvalPolicy": approval}
	if cwd != "" {
		params["cwd"] = cwd
	}
	if prefs != nil {
		if err := s.set("model", prefs.Model); err != nil {
			return r, nil, err
		}
		if prefs.Effort != "" {
			if err := s.set("reasoning_effort", prefs.Effort); err != nil {
				return r, nil, err
			}
		}
		if prefs.Fast {
			if err := s.set("fast", "on"); err != nil {
				return r, nil, err
			}
		}
		params["model"] = s.model
		if s.effort != "" {
			params["config"] = object{"model_reasoning_effort": s.effort}
		}
		params["serviceTier"] = nil
		if s.fast {
			params["serviceTier"] = s.tier()
		}
	}
	method := "thread/start"
	if id != "" {
		// Opening history must never acquire the desktop's writer lease.
		method = "thread/read"
		params = object{"threadId": id, "includeTurns": includeTurns}
	}
	raw, err := c.transport.Call(ctx, method, params)
	if err != nil {
		return r, nil, err
	}
	if err = json.Unmarshal(raw, &r); err != nil {
		return r, nil, err
	}
	if r.Thread.ID == "" || id != "" && r.Thread.ID != id {
		return r, nil, errors.New("unexpected Codex thread")
	}
	if prefs == nil {
		s.model = first(r.Model, r.Thread.Model)
		s.effort = first(r.ReasoningEffort, r.Thread.ReasoningEffort)
		s.fast = r.ServiceTier == "priority" || r.ServiceTier == "fast" || (r.ServiceTier != "" && r.ServiceTier == s.selected().Fast)
		if id != "" && c.stored != nil {
			for _, o := range c.stored(id) {
				switch o.ID {
				case "fast":
					s.fast = o.CurrentValue == "on"
					if v, ok := o.Meta["preferred"].(bool); ok {
						s.fast = v
					}
				case "reasoning_effort":
					s.effort = o.CurrentValue
				case "model":
					if len(s.models) == 0 {
						for _, v := range o.Options.Flatten() {
							s.models = append(s.models, codexModel{ID: v.Value, Name: v.Name})
						}
					}
					if model == "" {
						model = o.CurrentValue
					}
				}
			}
		}
		if c.shared && r.Thread.Model != "" {
			// A phone cache can predate the desktop's last completed turn.
			s.model = r.Thread.Model
			s.effort = first(r.Thread.ReasoningEffort, s.effort)
		} else if model != "" {
			_ = s.set("model", model)
		}
	}
	s.normalize()
	c.mu.Lock()
	if existing, ok := c.sessions[r.Thread.ID]; ok {
		// A refresh can race a send or a settings change.
		s = existing
	}
	if settings, ok := c.desktopSettings[r.Thread.ID]; ok {
		settings.apply(&s)
		delete(c.desktopSettings, r.Thread.ID)
	}
	c.sessions[r.Thread.ID] = s
	c.mu.Unlock()
	return r, s.options(), nil
}

func (c *Codex) NewSession(ctx context.Context, cwd, mode string) (p.NewSessionResponse, error) {
	return c.NewConfiguredSession(ctx, cwd, mode, nil)
}

func (c *Codex) NewConfiguredSession(ctx context.Context, cwd, mode string, prefs *appwire.CodexPreferences) (p.NewSessionResponse, error) {
	r, o, err := c.open(ctx, "", cwd, mode, "", false, prefs)
	return p.NewSessionResponse{SessionID: r.Thread.ID, ConfigOptions: o}, err
}

func (c *Codex) LoadSessionScoped(ctx context.Context, id, cwd, mode, model string) (p.LoadSessionResponse, []appwire.Event, error) {
	if id == "" {
		return p.LoadSessionResponse{}, nil, errors.New("missing thread ID")
	}
	r, o, err := c.open(ctx, id, cwd, mode, model, true, nil)
	if err != nil {
		return p.LoadSessionResponse{}, nil, err
	}
	// Keep replay isolated from live streams on other sessions.
	replay := NewClient(c.cfg)
	replay.startLoadCapture(id)
	turns := r.Thread.Turns
	if r.Thread.HistoryMode == "paginated" || r.TurnsBackwardsCursor != "" || r.ItemsBackwardsCursor != "" {
		turns, err = c.history(ctx, id)
		if err != nil {
			return p.LoadSessionResponse{}, nil, err
		}
	}
	for _, turn := range turns {
		for _, item := range turn.Items {
			renderItem(replay, id, item, true, true)
		}
	}
	return p.LoadSessionResponse{ConfigOptions: o}, replay.finishLoadCapture(), nil
}

func (c *Codex) LoadSession(ctx context.Context, id, cwd, mode, model string) (p.LoadSessionResponse, error) {
	if id == "" {
		return p.LoadSessionResponse{}, errors.New("missing thread ID")
	}
	_, opts, err := c.open(ctx, id, cwd, mode, model, false, nil)
	return p.LoadSessionResponse{ConfigOptions: opts}, err
}

func (c *Codex) ListSessions(ctx context.Context, cwd string) ([]domain.SessionSummary, error) {
	return c.listThreads(ctx, cwd, false)
}

func (c *Codex) ArchivedSessions(ctx context.Context) ([]string, error) {
	rows, err := c.listThreads(ctx, "", true)
	if err != nil {
		return nil, err
	}
	ids := make([]string, 0, len(rows))
	for _, row := range rows {
		if row.SessionID != "" {
			ids = append(ids, row.SessionID)
		}
	}
	return ids, nil
}
func (c *Codex) listThreads(ctx context.Context, cwd string, archived bool) ([]domain.SessionSummary, error) {
	params := object{"limit": 100, "sortKey": "updated_at", "archived": archived}
	if cwd != "" {
		params["cwd"] = cwd
	}
	var result []domain.SessionSummary
	for {
		raw, err := c.transport.Call(ctx, "thread/list", params)
		if err != nil {
			return nil, err
		}
		var page struct {
			Data       []threadData
			NextCursor string
		}
		if err = json.Unmarshal(raw, &page); err != nil {
			return nil, err
		}
		for _, t := range page.Data {
			if c.shared && !archived {
				c.mu.Lock()
				c.desktopMeta[t.ID] = threadData{CreatedAt: t.CreatedAt, CWD: t.CWD, Name: first(t.Name, t.Preview)}
				c.mu.Unlock()
			}
			result = append(result, domain.SessionSummary{SessionID: t.ID, Title: first(t.Name, t.Preview), CWD: t.CWD, Runtime: "codex", CreatedAt: t.creationTime(), UpdatedAt: time.Unix(t.UpdatedAt, 0).UTC()})
		}
		if page.NextCursor == "" || params["cursor"] == page.NextCursor {
			break
		}
		params["cursor"] = page.NextCursor
	}
	return result, nil
}

func (c *Codex) CurrentOptions(id string) ([]p.SessionConfigOption, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	s, ok := c.sessions[id]
	if !ok {
		return nil, fmt.Errorf("unknown session %q", id)
	}
	return s.options(), nil
}

func (c *Codex) ModelOptions(ctx context.Context, id string, force bool) ([]p.SessionConfigOption, error) {
	models, cached := c.catalog.read(ctx, force)
	c.mu.Lock()
	defer c.mu.Unlock()
	s, ok := c.sessions[id]
	if !ok {
		return nil, fmt.Errorf("unknown session %q", id)
	}
	if len(models) > 0 {
		s.models = models
	}
	s.cached = cached
	s.normalize()
	c.sessions[id] = s
	return s.options(), nil
}

func (c *Codex) SetMode(ctx context.Context, id, mode string) error {
	return c.SetConfigOption(ctx, id, "mode", mode)
}

func (c *Codex) SetConfigOption(ctx context.Context, id, key, value string) error {
	c.mu.Lock()
	s, ok := c.sessions[id]
	c.mu.Unlock()
	if !ok {
		return errors.New("unknown session")
	}
	if err := s.set(key, value); err != nil {
		return err
	}
	if c.shared {
		if _, err := c.transport.Call(ctx, "thread/settings/update", s.updateParams(id, key)); err != nil {
			return err
		}
	}
	c.mu.Lock()
	s, ok = c.sessions[id]
	if !ok {
		c.mu.Unlock()
		return errors.New("unknown session")
	}
	if err := s.set(key, value); err != nil {
		c.mu.Unlock()
		return err
	}
	c.sessions[id] = s
	c.mu.Unlock()
	opts := s.options()
	category, typ := "model", appwire.EventModelChanged
	if key == "mode" {
		category, typ = "mode", appwire.EventModeChanged
	}
	if ev := configOptionEvent(id, opts, category, typ, &p.ConfigOptionUpdate{SessionUpdate: "config_option_update", ConfigOptions: opts}); ev != nil {
		c.emit(*ev)
	}
	return nil
}

// A backwards cursor can point inside a turn. Re-read the paged view
// from its beginning so the anchor is neither skipped nor replayed twice.
func (c *Codex) history(ctx context.Context, id string) ([]nativeTurn, error) {
	params := object{"threadId": id, "sortDirection": "asc", "itemsView": "full", "limit": 32}
	seen := map[string]bool{}
	var turns []nativeTurn
	for {
		raw, err := c.transport.Call(ctx, "thread/turns/list", params)
		if err != nil {
			return nil, err
		}
		var page struct {
			Data       []nativeTurn
			NextCursor string
		}
		if err = json.Unmarshal(raw, &page); err != nil {
			return nil, err
		}
		turns = append(turns, page.Data...)
		if page.NextCursor == "" {
			return turns, nil
		}
		if seen[page.NextCursor] {
			return nil, errors.New("repeated history cursor")
		}
		seen[page.NextCursor] = true
		params["cursor"] = page.NextCursor
	}
}

// turn/completed arrives on the same ordered stream as the final delta.
func (c *Codex) CompletionAnchor(id string) *appwire.NotificationAnchor {
	return c.completionSnapshot(id)
}

func missingCodexThread(err error, id string) bool {
	var rpc *RPCError
	if !errors.As(err, &rpc) || rpc.Code != -32600 {
		return false
	}
	switch rpc.Message {
	case "thread not loaded: " + id, "thread not found: " + id, "no rollout found for thread id " + id:
		return true
	}
	return false
}

// ArchiveSession uses Codex's reversible archive, never a filesystem delete.
func (c *Codex) ArchiveSession(ctx context.Context, id string) error {
	raw, err := c.transport.Call(ctx, "thread/read", object{"threadId": id, "includeTurns": false})
	if err != nil && !missingCodexThread(err, id) {
		return err
	}
	c.mu.Lock()
	busy := c.turns[id] != nil
	c.mu.Unlock()
	if busy {
		return errors.New("Codex session is busy")
	}
	if err == nil {
		var r struct {
			Thread struct {
				ID     string
				Status struct{ Type string }
			}
		}
		if json.Unmarshal(raw, &r) != nil || r.Thread.ID != id || (r.Thread.Status.Type != "idle" && r.Thread.Status.Type != "notLoaded") {
			return errors.New("Codex session is not idle")
		}
		if _, err = c.transport.Call(ctx, "thread/archive", object{"threadId": id}); err != nil && !missingCodexThread(err, id) {
			return err
		}
	}
	c.mu.Lock()
	delete(c.sessions, id)
	delete(c.desktopMeta, id)
	c.mu.Unlock()
	return nil
}
