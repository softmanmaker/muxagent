package codexbridge

import (
	"context"
	"crypto/sha256"
	"fmt"
	"net"

	"github.com/Microsoft/go-winio"
	"golang.org/x/sys/windows"
)

func endpoint(dir string) (string, string, error) {
	u, err := windows.GetCurrentProcessToken().GetTokenUser()
	if err != nil {
		return "", "", err
	}
	sid := u.User.Sid.String()
	return fmt.Sprintf(`\\.\pipe\muxagent-codex-%s-%x`, sid, sha256.Sum256([]byte(dir))), sid, nil
}

func listen(dir string) (net.Listener, error) {
	path, sid, err := endpoint(dir)
	if err != nil {
		return nil, err
	}
	// go-winio sets FILE_PIPE_REJECT_REMOTE_CLIENTS for all server instances.
	return winio.ListenPipe(path, &winio.PipeConfig{SecurityDescriptor: "O:" + sid + "D:P(A;;GA;;;" + sid + ")", InputBufferSize: 65536, OutputBufferSize: 65536})
}
func dial(ctx context.Context, dir string) (net.Conn, error) {
	path, sid, err := endpoint(dir)
	if err != nil {
		return nil, err
	}
	c, err := winio.DialPipeContext(ctx, path)
	if err != nil {
		return nil, err
	}
	if f, ok := c.(interface{ Fd() uintptr }); ok {
		sd, e := windows.GetSecurityInfo(windows.Handle(f.Fd()), windows.SE_KERNEL_OBJECT, windows.OWNER_SECURITY_INFORMATION)
		if e == nil {
			owner, _, e := sd.Owner()
			if e == nil && owner.String() == sid {
				return c, nil
			}
		}
	}
	c.Close()
	return nil, windows.ERROR_ACCESS_DENIED
}
