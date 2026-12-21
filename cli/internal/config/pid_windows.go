package config

import "golang.org/x/sys/windows"

// Signal(0) is unsupported on Windows. Do not clear the lock of a live daemon.
func ProcessAlive(pid int) bool {
	if pid <= 0 {
		return false
	}
	h, err := windows.OpenProcess(windows.SYNCHRONIZE, false, uint32(pid))
	if err != nil {
		return err == windows.ERROR_ACCESS_DENIED
	}
	defer windows.CloseHandle(h)
	result, err := windows.WaitForSingleObject(h, 0)
	return err != nil || result != windows.WAIT_OBJECT_0
}
