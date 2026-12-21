package agentchat

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestSessionDownload(t *testing.T) {
	dir := t.TempDir()
	s := &Service{}
	s.SetSessionCWD("s", dir)
	path := filepath.Join(dir, "包 (1).zip")
	data := bytes.Repeat([]byte{0, 255, 42}, downloadChunkSize/3+2)
	require.NoError(t, os.WriteFile(path, data, 0o600))
	call := func(p downloadRequest) (any, string) {
		return s.HandleRPC(context.Background(), rpcRequest(t, "fs.download", p))
	}
	p := downloadRequest{SessionID: "s", Path: path}
	first, msg := call(p)
	require.Empty(t, msg)
	page := first.(downloadPage)
	require.Len(t, page.Data, downloadChunkSize)
	p.Path = filepath.Base(path)
	p.Offset = int64(len(page.Data))
	_, msg = call(p)
	require.NotEmpty(t, msg)
	p.Version = page.Version
	next, msg := call(p)
	require.Empty(t, msg)
	require.Equal(t, data, append(page.Data, next.(downloadPage).Data...))
	require.NoError(t, os.Truncate(path, 0))
	_, msg = call(p)
	require.NotEmpty(t, msg)
	empty, msg := call(downloadRequest{SessionID: "s", Path: path})
	require.Empty(t, msg)
	require.NotNil(t, empty.(downloadPage).Data)
	require.Empty(t, empty.(downloadPage).Data)
	outside := filepath.Join(t.TempDir(), "private")
	require.NoError(t, os.WriteFile(outside, data, 0o600))
	rel, err := filepath.Rel(dir, outside)
	require.NoError(t, err)
	for _, bad := range []downloadRequest{
		{SessionID: "s", Path: outside}, {SessionID: "s", Path: rel}, {SessionID: "s", Path: dir},
		{SessionID: "unknown", Path: path}, {SessionID: "s", Path: path, Offset: -1},
	} {
		_, msg = call(bad)
		require.NotEmpty(t, msg)
	}
	if os.Symlink(outside, filepath.Join(dir, "link")) == nil {
		_, msg = call(downloadRequest{SessionID: "s", Path: "link"})
		require.NotEmpty(t, msg)
	}
}
