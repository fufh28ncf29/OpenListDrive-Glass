//go:build !windows

package api

import "os/exec"

func hideCmdWindow(_ *exec.Cmd) {}
