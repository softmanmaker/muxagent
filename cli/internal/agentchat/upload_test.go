package agentchat

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestSessionUpload(t *testing.T) {
	s := New(Config{})
	t.Cleanup(s.uploads.close)
	s.SetSessionCWD("a", t.TempDir())
	s.SetSessionCWD("b", t.TempDir())
	call := func(p uploadRequest) (any, string) { return s.HandleRPC(t.Context(), rpcRequest(t, "fs.upload", p)) }
	p := uploadRequest{SessionID: "a", Name: "报告 1.pdf", Total: 4, Data: []byte{0, 255}}
	for _, name := range []string{"../bad", "..\\bad", "a:b", "/bad", "..", "bad\nname", ""} {
		bad := p
		bad.Name = name
		_, msg := call(bad)
		require.NotEmpty(t, msg)
	}
	bad := p
	bad.Total = maxUploadSize + 1
	_, msg := call(bad)
	require.NotEmpty(t, msg)
	result, msg := call(p)
	require.Empty(t, msg)
	first := result.(uploadReply)
	require.Empty(t, first.Path)
	require.EqualValues(t, 2, first.Offset)
	p.ID = first.ID
	_, msg = call(p)
	require.NotEmpty(t, msg)
	p.Offset = 2
	p.SessionID = "b"
	_, msg = call(p)
	require.NotEmpty(t, msg)
	p.SessionID = "a"
	p.Data = []byte{1, 2}
	result, msg = call(p)
	require.Empty(t, msg)
	path := result.(uploadReply).Path
	require.Equal(t, p.Name, filepath.Base(path))
	data, err := os.ReadFile(path)
	require.NoError(t, err)
	require.Equal(t, []byte{0, 255, 1, 2}, data)
	_, msg = call(p)
	require.NotEmpty(t, msg)
	result, msg = call(uploadRequest{SessionID: "a", Name: p.Name})
	require.Empty(t, msg)
	require.NotEqual(t, path, result.(uploadReply).Path)
	p.ID = ""
	p.Offset = 0
	result, msg = call(p)
	require.Empty(t, msg)
	id := result.(uploadReply).ID
	partial := s.uploads.files[id].name
	_, msg = call(uploadRequest{SessionID: "a", ID: id, Cancel: true})
	require.Empty(t, msg)
	require.NoFileExists(t, partial)
	require.NoError(t, s.Close(t.Context()))
	require.NoFileExists(t, path)
}
