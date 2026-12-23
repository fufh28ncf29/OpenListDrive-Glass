// Copied into the pinned openlistlib package for the iOS build only.
package openlistlib

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"runtime/debug"
	"strings"
	"sync/atomic"
	"sync"

	"github.com/OpenListTeam/OpenList/v4/cmd/flags"
	"github.com/OpenListTeam/OpenList/v4/pkg/utils"
	log "github.com/sirupsen/logrus"
)

// Only send fixed labels during bootstrap. Raw messages can contain passwords,
// paths, storage configuration and DB connection strings.
type driveProgress struct {
	cb     LogCallback
	last   atomic.Value
	active atomic.Bool
	mu sync.Mutex
}

func (h *driveProgress) mark(step string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.cb == nil { return }
	h.last.Store(step)
	h.cb.OnLog(-1, 0, step)
}

func (h *driveProgress) Levels() []log.Level {
	return []log.Level{log.FatalLevel, log.PanicLevel, log.InfoLevel}
}

func (h *driveProgress) Fire(e *log.Entry) error {
	if !h.active.Load() {
		return nil
	}
	m := e.Message
	switch {
	case strings.HasPrefix(m, "reading config file:"):
		h.mark("读取 OpenList 配置")
	case strings.HasPrefix(m, "config file not exists"):
		h.mark("生成默认配置")
	case strings.HasPrefix(m, "load config from env"):
		h.mark("加载运行环境")
	case strings.HasPrefix(m, "auto memory limit:"):
		h.mark("准备临时目录与网络")
	case strings.HasPrefix(m, "init logrus"):
		h.mark("准备系统 SQLite")
	case m == "drive:sqlite-open":
		h.mark("系统 SQLite · 连接 data.db")
	case m == "drive:sqlite-migrate":
		h.mark("系统 SQLite · 迁移数据表")
	case m == "drive:users":
		h.mark("创建用户与设置")
	case m == "drive:online":
		h.mark("初始化限流与搜索")
	case m == "drive:admin":
		h.mark("建立本机管理员")
	case e.Level == log.FatalLevel || e.Level == log.PanicLevel:
		switch {
		case strings.Contains(m, "database"), strings.Contains(m, "db name"):
			h.mark("数据库打开失败")
		case strings.Contains(m, "temp dir"):
			h.mark("临时目录不可写")
		case strings.Contains(m, "config"):
			h.mark("配置读写失败")
		default:
			h.mark("内核初始化报告致命错误")
		}
	}
	return nil
}

// Upstream installs its mobile exit callback only AFTER bootstrap.Init.
// Unwind a synchronous log.Fatal rather than exiting the entire guest process.
// Never resume the failed statement. Leave upstream's final callback in place
// on success. Only the initiating goroutine can be recovered here.
func driveGuard(cb LogCallback, run func() error) (err error) {
	h := &driveProgress{cb: cb}
	h.active.Store(true)
	std, util := log.StandardLogger(), utils.Log
	stdExit, utilExit := std.ExitFunc, util.ExitFunc
	std.AddHook(h)
	if util != std {
		util.AddHook(h)
	}
	defer func() {
		h.active.Store(false)
		h.mu.Lock()
		h.cb = nil
		h.mu.Unlock()
		if p := recover(); p != nil {
			err = fmt.Errorf("OpenList 初始化中止（%v）", h.last.Load())
		}
		if err != nil {
			std.ExitFunc = stdExit
		}
		if util != std {
			util.ExitFunc = utilExit
		}
	}()
	h.mark("进入 OpenList bootstrap")
	stop := func(code int) { panic(code) }
	std.ExitFunc, util.ExitFunc = stop, stop
	return run()
}

// Repair only generated paths from a previous iOS sandbox. Never substitute a
// missing database with an empty one or change a custom storage location.
func drivePrepare(dir string) error {
	if !filepath.IsAbs(dir) {
		return errors.New("本机数据目录必须是绝对路径")
	}
	probe, err := os.CreateTemp(dir, ".drive-write-*")
	if err != nil {
		return errors.New("Go 无法写入本机数据目录")
	}
	probe.Close()
	os.Remove(probe.Name())
	file := filepath.Join(dir, "config.json")
	raw, err := os.ReadFile(file)
	if os.IsNotExist(err) {
		return nil
	}
	if err != nil {
		return errors.New("无法读取本机配置，已保留原文件")
	}
	var config map[string]json.RawMessage
	if json.Unmarshal(raw, &config) != nil || config == nil {
		return errors.New("本机 config.json 无效，已保留原文件")
	}
	changed := false
	for _, key := range []struct{ group, name, tail string }{
		{"database", "db_file", "data.db"},
		{"", "temp_dir", "temp"},
		{"", "bleve_dir", "bleve"},
		{"log", "name", "log/log.log"},
	} {
		target := config
		if key.group != "" {
			target = nil
			if json.Unmarshal(config[key.group], &target) != nil {
				continue
			}
		}
		var old string
		dst := filepath.Join(dir, key.tail)
		if json.Unmarshal(target[key.name], &old) != nil || !filepath.IsAbs(old) ||
			!strings.HasSuffix(old, "/Library/Application Support/OpenList/"+key.tail) || old == dst {
			continue
		}
		if key.group == "database" {
			if info, err := os.Stat(dst); err != nil || !info.Mode().IsRegular() {
				return errors.New("检测到容器路径改变，当前目录没有原 data.db，已保留原配置")
			}
		}
		target[key.name], _ = json.Marshal(dst)
		if key.group != "" {
			config[key.group], _ = json.Marshal(target)
		}
		changed = true
	}
	if !changed {
		return nil
	}
	body, err := json.MarshalIndent(config, "", "  ")
	if err != nil {
		return errors.New("配置迁移失败")
	}
	tmp, err := os.CreateTemp(dir, ".drive-config-*")
	if err != nil {
		return errors.New("无法创建临时配置")
	}
	defer os.Remove(tmp.Name())
	_, writeErr := tmp.Write(body)
	if tmp.Close() != nil || writeErr != nil || os.Rename(tmp.Name(), file) != nil {
		return errors.New("无法保存新容器路径，已保留原配置")
	}
	return nil
}

// DriveInit is called once, serially, after SetConfigData.
func DriveInit(event Event, cb LogCallback) error {
	cb.OnLog(-1, 0, "Go 检查容器读写与配置")
	if err := drivePrepare(flags.DataDir); err != nil {
		return err
	}
	runtime.GOMAXPROCS(2)
	debug.SetMemoryLimit(128 << 20)
	return driveGuard(cb, func() error { return Init(event, cb) })
}
