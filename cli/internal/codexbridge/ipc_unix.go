//go:build !windows

package codexbridge

import (
	"context"
	"errors"
	"net"
	"os"
	"path/filepath"
	"syscall"
)

func listen(dir string) (net.Listener, error) {
	if err := os.MkdirAll(dir, 0700); err != nil {
		return nil, err
	}
	fi, err := os.Lstat(dir)
	if err != nil {
		return nil, err
	}
	if !fi.IsDir() || fi.Mode().Perm()&0077 != 0 {
		return nil, errors.New("Codex IPC directory must be private")
	}
	path := filepath.Join(dir, "desktop.sock")
	l, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if errors.Is(err, syscall.EADDRINUSE) {
		if fi, e := os.Lstat(path); e == nil && fi.Mode()&os.ModeSocket != 0 {
			c, e := net.Dial("unix", path)
			if e == nil {
				c.Close()
			} else if errors.Is(e, syscall.ECONNREFUSED) {
				if os.Remove(path) == nil {
					return net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
				}
			}
		}
	}
	return l, err
}

func dial(ctx context.Context, dir string) (net.Conn, error) {
	return (&net.Dialer{}).DialContext(ctx, "unix", filepath.Join(dir, "desktop.sock"))
}
