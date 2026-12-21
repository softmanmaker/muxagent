package agentchat

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
	"unicode"

	"github.com/google/uuid"
)

const maxUploadSize = 50 << 20

type uploadRequest struct {
	SessionID string `json:"sessionId"`
	ID        string `json:"id"`
	Name      string `json:"name"`
	Total     int64  `json:"total"`
	Offset    int64  `json:"offset"`
	Data      []byte `json:"data"`
	Cancel    bool   `json:"cancel"`
}

type uploadReply struct {
	ID     string `json:"id"`
	Offset int64  `json:"offset"`
	Path   string `json:"path,omitempty"`
}

type upload struct {
	session, name string
	offset, total int64
	file          *os.File
	expiry        *time.Timer
}

type uploadStore struct {
	sync.Mutex
	closed   bool
	files    map[string]*upload
	reserved int64
}

// Only remove the file we created, never recursively delete a supplied path.
func (store *uploadStore) remove(id string) {
	u := store.files[id]
	if u == nil {
		return
	}
	if u.expiry != nil {
		u.expiry.Stop()
	}
	if u.file != nil {
		u.file.Close()
	}
	os.Remove(u.name)
	os.Remove(filepath.Dir(u.name))
	store.reserved -= u.total
	delete(store.files, id)
}

func (store *uploadStore) close() {
	store.Lock()
	defer store.Unlock()
	store.closed = true
	for id := range store.files {
		store.remove(id)
	}
}

func (s *Service) uploadChunk(raw json.RawMessage) (any, string) {
	var p uploadRequest
	if json.Unmarshal(raw, &p) != nil || len(p.Data) > 512<<10 || p.Total < 0 || p.Total > maxUploadSize ||
		p.Offset < 0 || p.Offset > p.Total || int64(len(p.Data)) > p.Total-p.Offset {
		return nil, "invalid upload"
	}
	if _, ok := s.SessionCWD(p.SessionID); !ok {
		return nil, "unknown session"
	}
	store := &s.uploads
	store.Lock()
	defer store.Unlock()
	if store.closed {
		return nil, "service closed"
	}
	u := store.files[p.ID]
	if p.ID != "" && (u == nil || u.session != p.SessionID || u.file == nil) {
		return nil, "unknown upload"
	}
	if p.Cancel && u != nil {
		store.remove(p.ID)
		return uploadReply{ID: p.ID}, ""
	}
	if p.Cancel || (len(p.Data) == 0 && p.Total != 0) {
		return nil, "empty upload chunk"
	}
	if u == nil {
		if p.Offset != 0 || len(p.Name) > 180 || !filepath.IsLocal(p.Name) || p.Name == "." ||
			strings.TrimSpace(p.Name) != p.Name || strings.HasSuffix(p.Name, ".") ||
			strings.ContainsAny(p.Name, "/\\:") || strings.IndexFunc(p.Name, unicode.IsControl) >= 0 {
			return nil, "invalid upload filename or offset"
		}
		if len(store.files) >= 256 || store.reserved+p.Total > 512<<20 {
			return nil, "upload storage full"
		}
		dir, err := os.MkdirTemp("", "muxagent-upload-")
		if err != nil {
			return nil, "cannot create upload directory"
		}
		name := filepath.Join(dir, p.Name)
		f, err := os.OpenFile(name, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
		if err != nil {
			os.Remove(dir)
			return nil, "cannot create upload file"
		}
		if store.files == nil {
			store.files = make(map[string]*upload)
		}
		p.ID = uuid.NewString()
		u = &upload{session: p.SessionID, name: name, total: p.Total, file: f}
		store.files[p.ID] = u
		store.reserved += p.Total
	} else if u.total != p.Total || u.offset != p.Offset || filepath.Base(u.name) != p.Name {
		return nil, "upload metadata or offset mismatch"
	}
	if _, err := u.file.Write(p.Data); err != nil {
		store.remove(p.ID)
		return nil, "upload write failed"
	}
	u.offset += int64(len(p.Data))
	reply := uploadReply{ID: p.ID, Offset: u.offset}
	ttl := 10 * time.Minute
	if u.offset == u.total {
		err := u.file.Close()
		u.file = nil
		if err != nil {
			store.remove(p.ID)
			return nil, "upload close failed"
		}
		reply.Path = u.name
		ttl = 24 * time.Hour
	}
	// A timer that has already fired may still be waiting for the lock.
	if u.expiry != nil {
		u.expiry.Stop()
	}
	id, offset := p.ID, u.offset
	u.expiry = time.AfterFunc(ttl, func() {
		store.Lock()
		defer store.Unlock()
		if current := store.files[id]; current != nil && current.offset == offset {
			store.remove(id)
		}
	})
	return reply, ""
}
