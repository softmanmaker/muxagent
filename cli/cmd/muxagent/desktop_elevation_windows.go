package main

import "golang.org/x/sys/windows"

func desktopLauncherElevated() bool {
	return windows.GetCurrentProcessToken().IsElevated()
}
