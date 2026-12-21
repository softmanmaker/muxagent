package agentchat

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

const downloadChunkSize = 512 << 10

type downloadRequest struct {
	SessionID string `json:"sessionId"`
	Path      string `json:"path"`
	Offset    int64  `json:"offset"`
	Version   string `json:"version"`
}

type downloadPage struct {
	Offset  int64  `json:"offset"`
	Total   int64  `json:"total"`
	Version string `json:"version"`
	Data    []byte `json:"data"`
}

// Each page is independently scoped to the session. No descriptors or
// whole-file buffers survive an interrupted download.
func (s *Service) downloadChunk(raw json.RawMessage) (any, string) {
	var p downloadRequest
	if json.Unmarshal(raw, &p) != nil || p.Offset < 0 || p.Path == "" || len(p.Path) > 32768 {
		return nil, "invalid download request"
	}
	cwd, ok := s.SessionCWD(p.SessionID)
	if !ok || !filepath.IsAbs(cwd) {
		return nil, "unknown session"
	}
	name := filepath.FromSlash(p.Path)
	if filepath.IsAbs(name) {
		var err error
		name, err = filepath.Rel(cwd, name)
		if err != nil {
			return nil, "path outside project"
		}
	}
	if !filepath.IsLocal(name) || (filepath.Separator == '\\' && strings.Contains(name, ":")) {
		return nil, "path outside project"
	}
	root, err := os.OpenRoot(cwd)
	if err != nil {
		return nil, "project unavailable"
	}
	defer root.Close()
	// Check before opening to avoid blocking on named pipes. OpenRoot also
	// enforces containment during the open, including symlink resolution.
	info, err := root.Stat(name)
	if err != nil || !info.Mode().IsRegular() {
		return nil, "file unavailable"
	}
	file, err := root.Open(name)
	if err != nil {
		return nil, "file unavailable"
	}
	defer file.Close()
	before, err := file.Stat()
	if err != nil || !before.Mode().IsRegular() || !os.SameFile(info, before) {
		return nil, "file unavailable"
	}
	size := before.Size()
	version := fmt.Sprintf("%d:%d", size, before.ModTime().UnixNano())
	if p.Offset > size || (p.Offset > 0 && p.Version == "") || (p.Version != "" && p.Version != version) {
		return nil, "file changed"
	}
	data := make([]byte, min(int64(downloadChunkSize), size-p.Offset))
	if len(data) > 0 {
		if _, err = file.ReadAt(data, p.Offset); err != nil {
			return nil, "file read failed"
		}
	}
	after, err := file.Stat()
	if err != nil || after.Size() != size || !after.ModTime().Equal(before.ModTime()) {
		return nil, "file changed"
	}
	return downloadPage{Offset: p.Offset, Total: size, Version: version, Data: data}, ""
}
