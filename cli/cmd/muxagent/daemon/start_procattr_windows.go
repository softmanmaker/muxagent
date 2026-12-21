//go:build windows

package daemon

import (
	"syscall"

	"golang.org/x/sys/windows"
)

func daemonSysProcAttr() *syscall.SysProcAttr {
	return &syscall.SysProcAttr{
		// Do not attach the background daemon to the launching PowerShell console.
		CreationFlags: syscall.CREATE_NEW_PROCESS_GROUP | windows.CREATE_NO_WINDOW,
	}
}
