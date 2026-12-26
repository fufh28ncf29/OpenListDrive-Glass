package api

import (
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/subtle"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"path"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
)

//go:embed app_ui.html
var shellTemplate []byte

//go:embed workbench/files.css
var workbenchAsset0 []byte

//go:embed workbench/react.min.js
var workbenchAsset1 []byte

//go:embed workbench/react-dom.min.js
var workbenchAsset2 []byte

//go:embed workbench/files.js
var workbenchAsset3 []byte

//go:embed workbench/viewer.js
var workbenchAsset4 []byte

var appShellPage = bytes.Replace(shellTemplate, []byte("<!--WORKBENCH-->"), bytes.Join([][]byte{
	[]byte("<style>"), workbenchAsset0, []byte("</style><script>"),
	workbenchAsset1, []byte("\n;"),
	workbenchAsset2, []byte("\n;"),
	workbenchAsset3, []byte("\n;"),
	workbenchAsset4, []byte("</script>"),
}, nil), 1)

type AppSiteSummary struct {
	ID        string `json:"id"`
	Name      string `json:"name"`
	Kind      string `json:"kind"`
	BaseURL   string `json:"base_url"`
	IsLocal   bool   `json:"is_local"`
	AuthState string `json:"auth_state"`
	Token     string `json:"-"`
}

type AppHostTransfer struct {
	ID             string  `json:"id"`
	FileName       string  `json:"file_name"`
	RemotePath     string  `json:"remote_path"`
	Direction      string  `json:"direction"` // upload | download | move | copy
	Origin         string  `json:"origin"`
	State          string  `json:"state"` // running | queued | verifying | paused | completed | failed
	TotalBytes     int64   `json:"total_bytes"`
	CompletedBytes int64   `json:"completed_bytes"`
	SpeedBps       int64   `json:"speed_bps"`
	ProgressPct    float64 `json:"progress_pct"`
	Error          string  `json:"error,omitempty"`
	CanCancel      bool    `json:"can_cancel"`
	Source         string  `json:"source"` // host | engine
}

type AppHostStatus struct {
	Platform          string            `json:"platform"` // windows | macos | ios | android
	AppVersion        string            `json:"app_version,omitempty"`
	ActiveSiteID      string            `json:"active_site_id"`
	Sites             []AppSiteSummary  `json:"sites"`
	Capabilities      map[string]bool   `json:"capabilities"`
	LocalService      map[string]any    `json:"local_service,omitempty"`
	MountStatus       map[string]any    `json:"mount_status,omitempty"`
	SyncTasks         []map[string]any  `json:"sync_tasks,omitempty"`
	HostTransfers     []AppHostTransfer `json:"host_transfers,omitempty"`
	UploadSpeedBps    int64             `json:"upload_speed_bps"`
	DownloadSpeedBps  int64             `json:"download_speed_bps"`
	StorageFootprint  map[string]any    `json:"storage_footprint,omitempty"`
	ServiceLogPreview []string          `json:"service_log_preview,omitempty"`
	UpdatedAt         int64             `json:"updated_at"`
}

type engineTransferJob struct {
	AppHostTransfer
	cancel context.CancelFunc
}

type appRuntimeState struct {
	mu           sync.RWMutex
	host         AppHostStatus
	transfers    []*engineTransferJob
	transferSeq  atomic.Int64
}

func newAppRuntimeState() *appRuntimeState {
	return &appRuntimeState{
		host: AppHostStatus{
			Capabilities: map[string]bool{},
			Sites:        []AppSiteSummary{},
		},
	}
}

func (s *Server) appKey() string {
	hash := sha256.Sum256([]byte("glass-app:" + s.Token))
	return hex.EncodeToString(hash[:])
}

func (s *Server) authorizedApp(reqPath, token string) bool {
	if strings.HasPrefix(reqPath, "/v1/app/") ||
		strings.HasPrefix(reqPath, "/v1/config/") ||
		strings.HasPrefix(reqPath, "/v1/sync/") ||
		strings.HasPrefix(reqPath, "/v1/diagnostics/") ||
		reqPath == "/v1/scopes" ||
		reqPath == "/v1/favorites" {
		return subtle.ConstantTimeCompare([]byte(token), []byte(s.appKey())) == 1
	}
	return false
}

func (s *Server) appQueryAuthorized(r *http.Request) bool {
	if s.Token == "" {
		return true
	}
	k := strings.TrimSpace(r.URL.Query().Get("k"))
	if k != "" && subtle.ConstantTimeCompare([]byte(k), []byte(s.appKey())) == 1 {
		return true
	}
	got := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
	return got == s.Token || subtle.ConstantTimeCompare([]byte(got), []byte(s.appKey())) == 1
}

var appOpenListHTTP = &http.Client{
	Timeout: 28 * time.Second,
	Transport: &http.Transport{
		Proxy:               proxyUnlessLocalhostOrLAN,
		MaxIdleConns:        32,
		MaxIdleConnsPerHost: 16,
		IdleConnTimeout:     60 * time.Second,
	},
}

func (s *Server) callOpenListJSON(ctx context.Context, siteID, method, apiPath string, payload any) (map[string]any, error) {
	baseURL, token := s.resolveOpenListSession(siteID, "", "")
	if baseURL == "" {
		return nil, fmt.Errorf("未连接 OpenList 站点，请先在顶部选择或连接站点")
	}
	var body io.Reader
	if payload != nil {
		b, err := json.Marshal(payload)
		if err != nil {
			return nil, err
		}
		body = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, baseURL+apiPath, body)
	if err != nil {
		return nil, err
	}
	if payload != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if token != "" {
		req.Header.Set("Authorization", token)
	}
	resp, err := appOpenListHTTP.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()

	raw, err := io.ReadAll(io.LimitReader(resp.Body, 24<<20))
	if err != nil {
		return nil, err
	}
	var parsed map[string]any
	if err := json.Unmarshal(raw, &parsed); err != nil {
		return nil, fmt.Errorf("OpenList 响应异常 (%d): %s", resp.StatusCode, string(raw[:min(200, len(raw))]))
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, fmt.Errorf("OpenList HTTP %d", resp.StatusCode)
	}
	code, ok := parsed["code"].(float64)
	if !ok {
		return nil, fmt.Errorf("OpenList 响应缺少状态码")
	}
	if code != 200 {
		msg := firstContainerString(parsed, "message")
		if msg == "" {
			msg = fmt.Sprintf("OpenList error %d", int(code))
		}
		return parsed, fmt.Errorf("%s", msg)
	}
	return parsed, nil
}

func isSidecarFileName(name string) bool {
	lower := strings.ToLower(name)
	ext := strings.TrimPrefix(path.Ext(lower), ".")
	if ext == "nfo" || ext == "bif" {
		return true
	}
	if ext == "jpg" || ext == "jpeg" || ext == "png" || ext == "webp" {
		stem := strings.TrimSuffix(lower, "."+ext)
		for _, suf := range []string{"-poster", "-fanart", "-thumb", "-backdrop", "-landscape", "-clearlogo", "-banner"} {
			if strings.HasSuffix(stem, suf) {
				return true
			}
		}
		if stem == "poster" || stem == "fanart" || stem == "folder" || stem == "backdrop" || stem == "thumb" || stem == "cover" || stem == "clearlogo" {
			return true
		}
	}
	return false
}

func stemWithoutExt(name string) string {
	ext := path.Ext(name)
	return strings.TrimSuffix(name, ext)
}

func (s *Server) addEngineTransfer(job *engineTransferJob) {
	s.app.mu.Lock()
	s.app.transfers = append([]*engineTransferJob{job}, s.app.transfers...)
	if len(s.app.transfers) > 120 {
		s.app.transfers = s.app.transfers[:120]
	}
	s.app.mu.Unlock()
}

func validBatchName(name string) bool {
	return name != "" && name != "." && name != ".." && strings.TrimSpace(name) == name && !strings.ContainsAny(name, "/\\")
}

func validateBatchPaths(src, dst string, names []string) error {
	if !path.IsAbs(src) || !path.IsAbs(dst) || path.Clean(src) != src || path.Clean(dst) != dst || strings.EqualFold(src, dst) {
		return fmt.Errorf("请选择不同的有效目标目录")
	}
	for _, name := range names {
		if !validBatchName(name) {
			return fmt.Errorf("文件名无效")
		}
		for dir := dst; dir != "/"; dir = path.Dir(dir) {
			if strings.EqualFold(dir, path.Join(src, name)) {
				return fmt.Errorf("不能将目录放入自身或其子目录")
			}
		}
	}
	return nil
}

// A timeout or permission error is not proof that a server-side operation failed safely.
func isCrossStorageError(reply map[string]any) bool {
	message := strings.ToLower(firstContainerString(reply, "message"))
	for _, hint := range []string{"cross-storage", "cross storage", "cross-driver", "cross driver", "different storage", "different driver", "not in the same storage", "not in the same driver", "跨存储", "跨盘"} {
		if strings.Contains(message, hint) {
			return true
		}
	}
	return false
}

func (s *Server) runCrossDriveCopyOrMove(siteID, srcDir, dstDir string, names []string, removeSrc bool) string {
	id := fmt.Sprintf("eng-%d", s.app.transferSeq.Add(1))
	label := strings.Join(names, ", ")
	if len(names) > 1 {
		label = fmt.Sprintf("%s 等 %d 项", names[0], len(names))
	}
	dirVerb := "copy"
	origin := "跨盘流式复制"
	if removeSrc {
		dirVerb = "move"
		origin = "跨盘流式移动"
	}
	ctx, cancel := context.WithCancel(context.Background())
	job := &engineTransferJob{
		AppHostTransfer: AppHostTransfer{
			ID:         id,
			FileName:   label,
			RemotePath: path.Join(dstDir, names[0]),
			Direction:  dirVerb,
			Origin:     origin,
			State:      "running",
			CanCancel:  true,
			Source:     "engine",
		},
		cancel: cancel,
	}
	s.addEngineTransfer(job)

	go func() {
		defer cancel()
		baseURL, token := s.resolveOpenListSession(siteID, "", "")
		if baseURL == "" {
			s.app.mu.Lock()
			job.State = "failed"
			job.Error = "未连接 OpenList 站点"
			job.CanCancel = false
			s.app.mu.Unlock()
			return
		}
		streamHTTP := &http.Client{Timeout: 0, Transport: &http.Transport{Proxy: proxyUnlessLocalhostOrLAN}}

		var copyOne func(curSrcDir, curDstDir, itemName string) error
		copyOne = func(curSrcDir, curDstDir, itemName string) error {
			if ctx.Err() != nil {
				return ctx.Err()
			}
			srcPath := db.NormalizePath(path.Join(curSrcDir, itemName))
			dstPath := db.NormalizePath(path.Join(curDstDir, itemName))

			getRes, err := s.callOpenListJSON(ctx, siteID, http.MethodPost, "/api/fs/get", map[string]any{"path": srcPath})
			if err != nil {
				return err
			}
			data, _ := getRes["data"].(map[string]any)
			isDir, known := data["is_dir"].(bool)
			if !known {
				return fmt.Errorf("源文件类型未知，已停止中转")
			}
			if isDir {
				if _, err := s.callOpenListJSON(ctx, siteID, http.MethodPost, "/api/fs/mkdir", map[string]any{"path": dstPath}); err != nil {
					return err
				}
				listRes, err := s.callOpenListJSON(ctx, siteID, http.MethodPost, "/api/fs/list", map[string]any{
					"path": srcPath, "page": 1, "per_page": 0, "refresh": true,
				})
				if err != nil {
					return err
				}
				ldata, _ := listRes["data"].(map[string]any)
				contents, listed := ldata["content"].([]any)
				total, counted := ldata["total"].(float64)
				if !listed || !counted || total != float64(len(contents)) {
					return fmt.Errorf("目录内容不完整，已保留源目录")
				}
				for _, child := range contents {
					cm, _ := child.(map[string]any)
					cname, _ := cm["name"].(string)
					if !validBatchName(cname) {
						return fmt.Errorf("子项名称无效，已保留源目录")
					}
					if err := copyOne(srcPath, dstPath, cname); err != nil {
						return err
					}
				}
				return nil
			}

			rawURL := firstContainerString(data, "raw_url")
			size := mapInt64(data, "size")
			if _, ok := data["size"].(float64); !ok || size < 0 {
				return fmt.Errorf("源文件大小未知，已停止中转")
			}
			if rawURL == "" {
				sign := firstContainerString(data, "sign")
				rawURL = baseURL + "/d" + encodePathSegments(srcPath)
				if sign != "" {
					rawURL += "?sign=" + url.QueryEscape(sign)
				}
			}
			s.app.mu.Lock()
			job.FileName = itemName
			job.TotalBytes = size
			job.CompletedBytes = 0
			job.ProgressPct = 0
			s.app.mu.Unlock()

			dlReq, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
			if err != nil {
				return err
			}
			dlResp, err := streamHTTP.Do(dlReq)
			if err != nil {
				return err
			}
			defer dlResp.Body.Close()
			if dlResp.StatusCode < 200 || dlResp.StatusCode >= 300 {
				return fmt.Errorf("下载源文件失败 HTTP %d", dlResp.StatusCode)
			}

			// Stream directly from source response into OpenList /api/fs/put (zero local disk bloat!)
			started := time.Now()
			pr := &progressReader{
				r: dlResp.Body,
				onRead: func(n int64) {
					elapsed := time.Since(started).Seconds()
					s.app.mu.Lock()
					job.CompletedBytes += n
					if job.TotalBytes > 0 {
						pct := float64(job.CompletedBytes) / float64(job.TotalBytes) * 100
						if pct > 100 {
							pct = 100
						}
						job.ProgressPct = pct
					}
					if elapsed > 0.2 {
						job.SpeedBps = int64(float64(job.CompletedBytes) / elapsed)
					}
					s.app.mu.Unlock()
				},
			}
			putReq, err := http.NewRequestWithContext(ctx, http.MethodPut, baseURL+"/api/fs/put", pr)
			if err != nil {
				return err
			}
			putReq.Header.Set("Authorization", token)
			putReq.Header.Set("File-Path", url.PathEscape(dstPath))
			putReq.Header.Set("As-Task", "false")
			if size > 0 {
				putReq.ContentLength = size
			}
			putResp, err := streamHTTP.Do(putReq)
			if err != nil {
				return err
			}
			putBody, readErr := io.ReadAll(io.LimitReader(putResp.Body, 65536))
			putResp.Body.Close()
			if readErr != nil {
				return readErr
			}
			if putResp.StatusCode < 200 || putResp.StatusCode >= 300 {
				return fmt.Errorf("上传目标盘失败 HTTP %d", putResp.StatusCode)
			}
			var putJSON struct{ Code int }
			if json.Unmarshal(putBody, &putJSON) != nil || putJSON.Code != 200 {
				return fmt.Errorf("未收到有效的上传成功确认，已保留源文件")
			}
			if removeSrc {
				check, err := s.callOpenListJSON(ctx, siteID, http.MethodPost, "/api/fs/get", map[string]any{"path": dstPath, "refresh": true})
				dest, _ := check["data"].(map[string]any)
				dstSize, known := dest["size"].(float64)
				if err != nil || !known || dstSize != float64(size) || dest["is_dir"] != false || dest["name"] != itemName {
					return fmt.Errorf("目标文件校验失败，已保留源文件")
				}
			}
			return nil
		}

		for _, nm := range names {
			err := copyOne(srcDir, dstDir, nm)
			if err == nil && removeSrc {
				_, err = s.callOpenListJSON(ctx, siteID, http.MethodPost, "/api/fs/remove", map[string]any{
					"dir": srcDir, "names": []string{nm},
				})
			}
			if err != nil {
				s.app.mu.Lock()
				job.State = "failed"
				job.Error = err.Error()
				job.CanCancel = false
				s.app.mu.Unlock()
				return
			}
		}

		s.app.mu.Lock()
		job.State = "completed"
		job.ProgressPct = 100
		job.SpeedBps = 0
		job.CanCancel = false
		s.app.mu.Unlock()
	}()
	return id
}

type progressReader struct {
	r      io.Reader
	onRead func(int64)
}

func (p *progressReader) Read(b []byte) (int, error) {
	n, err := p.r.Read(b)
	if n > 0 && p.onRead != nil {
		p.onRead(int64(n))
	}
	return n, err
}

func encodePathSegments(remotePath string) string {
	parts := strings.Split(db.NormalizePath(remotePath), "/")
	for i, part := range parts {
		if part != "" {
			parts[i] = url.PathEscape(part)
		}
	}
	return strings.Join(parts, "/")
}

func (s *Server) registerAppHub() {
	if s.app == nil {
		s.app = newAppRuntimeState()
	}

	// Serve the Unified Apple Liquid Glass 2.0 App Shell
	s.mux.HandleFunc("/v1/app-ui", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Header().Set("Cache-Control", "no-store")
		_, _ = w.Write(appShellPage)
	})

	// Host Bootstrap: pushes active OpenList session, sites, capabilities, NAS devices, and initial state into engine-go!
	s.mux.HandleFunc("/v1/app/bootstrap", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		var req struct {
			SiteID        string                `json:"site_id"`
			OpenListURL   string                `json:"openlist_url"`
			OpenListToken string                `json:"openlist_token"`
			Platform      string                `json:"platform"`
			AppVersion    string                `json:"app_version"`
			Sites         []AppSiteSummary      `json:"sites"`
			Capabilities  map[string]bool       `json:"capabilities"`
			LocalService  map[string]any        `json:"local_service"`
			MountStatus   map[string]any        `json:"mount_status"`
			SyncTasks     []map[string]any      `json:"sync_tasks"`
			HostTransfers []AppHostTransfer     `json:"host_transfers"`
			NasDevices    []db.NasDeviceRow     `json:"nas_devices"`
			Scopes        []db.LibraryScope     `json:"scopes"`
			ScraperConfig *db.CinemaSettingsRow `json:"scraper_config"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 8<<20)).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		for i := range req.Scopes {
			sc := &req.Scopes[i]
			if strings.TrimSpace(sc.SiteID) == "" {
				sc.SiteID = req.SiteID
			}
			if strings.TrimSpace(sc.ScopeID) == "" {
				sc.ScopeID = deterministicScopeID(sc.SiteID, sc.Kind, sc.RootPath)
			}
		}
		if err := s.Store.ImportNativeSnapshot(r.Context(), req.NasDevices, req.Scopes, req.ScraperConfig); err != nil {
			http.Error(w, "native metadata import failed", http.StatusInternalServerError)
			return
		}
		if req.OpenListURL != "" {
			s.setOpenListSession(req.SiteID, req.OpenListURL, req.OpenListToken)
		}
		s.app.mu.Lock()
		if req.Platform != "" {
			s.app.host.Platform = req.Platform
		}
		if req.AppVersion != "" {
			s.app.host.AppVersion = req.AppVersion
		}
		if req.SiteID != "" {
			s.app.host.ActiveSiteID = req.SiteID
		}
		if req.Sites != nil {
			s.app.host.Sites = req.Sites
		}
		if req.Capabilities != nil {
			s.app.host.Capabilities = req.Capabilities
		}
		if req.LocalService != nil {
			s.app.host.LocalService = req.LocalService
		}
		if req.MountStatus != nil {
			s.app.host.MountStatus = req.MountStatus
		}
		if req.SyncTasks != nil {
			s.app.host.SyncTasks = req.SyncTasks
		}
		if req.HostTransfers != nil {
			s.app.host.HostTransfers = req.HostTransfers
		}
		s.app.host.UpdatedAt = time.Now().Unix()
		s.app.mu.Unlock()
		s.reconcileSync()

		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":      true,
			"app_key": s.appKey(),
		})
	})

	// Lightweight incremental host telemetry push (transfers, mount state, local service logs)
	s.mux.HandleFunc("/v1/app/host-state", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		var req struct {
			SiteID            string            `json:"site_id"`
			OpenListURL       string            `json:"openlist_url"`
			OpenListToken     string            `json:"openlist_token"`
			Sites             []AppSiteSummary  `json:"sites"`
			LocalService      map[string]any    `json:"local_service"`
			MountStatus       map[string]any    `json:"mount_status"`
			SyncTasks         []map[string]any  `json:"sync_tasks"`
			HostTransfers     []AppHostTransfer `json:"host_transfers"`
			UploadSpeedBps    *int64            `json:"upload_speed_bps"`
			DownloadSpeedBps  *int64            `json:"download_speed_bps"`
			StorageFootprint  map[string]any    `json:"storage_footprint"`
			ServiceLogPreview []string          `json:"service_log_preview"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4<<20)).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		if req.OpenListURL != "" {
			s.setOpenListSession(req.SiteID, req.OpenListURL, req.OpenListToken)
		}
		s.app.mu.Lock()
		if req.SiteID != "" {
			s.app.host.ActiveSiteID = req.SiteID
		}
		if req.Sites != nil {
			s.app.host.Sites = req.Sites
		}
		if req.LocalService != nil {
			s.app.host.LocalService = req.LocalService
		}
		if req.MountStatus != nil {
			s.app.host.MountStatus = req.MountStatus
		}
		if req.SyncTasks != nil {
			s.app.host.SyncTasks = req.SyncTasks
		}
		if req.HostTransfers != nil {
			s.app.host.HostTransfers = req.HostTransfers
		}
		if req.UploadSpeedBps != nil {
			s.app.host.UploadSpeedBps = *req.UploadSpeedBps
		}
		if req.DownloadSpeedBps != nil {
			s.app.host.DownloadSpeedBps = *req.DownloadSpeedBps
		}
		if req.StorageFootprint != nil {
			s.app.host.StorageFootprint = req.StorageFootprint
		}
		if req.ServiceLogPreview != nil {
			s.app.host.ServiceLogPreview = req.ServiceLogPreview
		}
		s.app.host.UpdatedAt = time.Now().Unix()
		s.app.mu.Unlock()
		s.reconcileSync()
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
	})

	// Unified App Shell Snapshot (consumed by app_ui.html on boot and polling)
	s.mux.HandleFunc("/v1/app/state", func(w http.ResponseWriter, r *http.Request) {
		ctx := r.Context()
		s.app.mu.RLock()
		hostCopy := s.app.host
		engTransfers := make([]AppHostTransfer, 0, len(s.app.transfers))
		for _, t := range s.app.transfers {
			engTransfers = append(engTransfers, t.AppHostTransfer)
		}
		s.app.mu.RUnlock()

		olURL, _ := s.resolveOpenListSession(hostCopy.ActiveSiteID, "", "")
		prefs, _ := s.Store.GetAppPrefs(ctx)
		scopes, _ := s.Store.ListScopes(ctx, hostCopy.ActiveSiteID, "")
		syncCfg := s.syncConfig()
		nasDevs, _ := s.Store.ListNasDevices(ctx)

		_ = json.NewEncoder(w).Encode(map[string]any{
			"host":             hostCopy,
			"openlist_url":     olURL,
			"engine_transfers": engTransfers,
			"prefs":            prefs,
			"scopes_count":     len(scopes),
			"nas_count":        len(nasDevs),
			"sync_config":      syncCfg,
			"hub_keys": map[string]string{
				"cinema": s.cinemaKey(),
				"photos": s.photosKey(),
				"music":  s.musicKey(),
				"books":  s.booksKey(),
			},
			"engine_logs": s.recentDiagLogs(120),
		})
	})

	// File Browser: List Directory + Sidecar Detection + SQLite Cache Upsert
	s.mux.HandleFunc("/v1/app/fs/list", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			SiteID  string `json:"site_id"`
			Path    string `json:"path"`
			Refresh bool   `json:"refresh"`
			Page    int    `json:"page"`
			PerPage int    `json:"per_page"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		dirPath := db.NormalizePath(req.Path)
		res, err := s.callOpenListJSON(r.Context(), req.SiteID, http.MethodPost, "/api/fs/list", map[string]any{
			"path": dirPath, "page": max(1, req.Page), "per_page": req.PerPage, "refresh": req.Refresh,
		})
		if err != nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"items": []any{}, "path": dirPath, "error": err.Error()})
			return
		}
		data, _ := res["data"].(map[string]any)
		rawItems, listed := data["content"].([]any)
		provider := firstContainerString(data, "provider")
		canWrite, _ := data["write"].(bool)

		// Detect sidecar posters / NFOs in the same directory so media cards show crisp posters and hide clutter!
		postersByStem := map[string]string{}
		nfoStems := map[string]bool{}
		for _, it := range rawItems {
			im, ok := it.(map[string]any)
			if !ok {
				continue
			}
			if isDir, _ := im["is_dir"].(bool); isDir {
				continue
			}
			nm := firstContainerString(im, "name")
			lower := strings.ToLower(nm)
			ext := strings.TrimPrefix(path.Ext(lower), ".")
			fullPath := db.NormalizePath(path.Join(dirPath, nm))
			if ext == "nfo" {
				nfoStems[strings.ToLower(stemWithoutExt(nm))] = true
			} else if ext == "jpg" || ext == "jpeg" || ext == "png" || ext == "webp" {
				stem := strings.ToLower(stemWithoutExt(nm))
				postersByStem[stem] = fullPath
				for _, suf := range []string{"-poster", "-thumb", "-fanart"} {
					if strings.HasSuffix(stem, suf) {
						postersByStem[strings.TrimSuffix(stem, suf)] = fullPath
					}
				}
			}
		}

		items := make([]map[string]any, 0, len(rawItems))
		var indexed []db.IndexedFile
		for _, it := range rawItems {
			im, ok := it.(map[string]any)
			if !ok {
				continue
			}
			nm := firstContainerString(im, "name")
			isDir, _ := im["is_dir"].(bool)
			sz := mapInt64(im, "size")
			sign := firstContainerString(im, "sign")
			thumb := firstContainerString(im, "thumb")
			modStr := firstContainerString(im, "modified")
			var modUnix float64
			if t, perr := time.Parse(time.RFC3339, modStr); perr == nil {
				modUnix = float64(t.Unix())
			}
			fullPath := db.NormalizePath(path.Join(dirPath, nm))
			ext := strings.TrimPrefix(strings.ToLower(path.Ext(nm)), ".")
			stem := strings.ToLower(stemWithoutExt(nm))
			posterPath := postersByStem[stem]
			thumbProxy := ""
			if thumb != "" {
				thumbProxy = fmt.Sprintf("/v1/app/fs/thumb?site_id=%s&url=%s&k=%s",
					url.QueryEscape(req.SiteID), url.QueryEscape(thumb), url.QueryEscape(s.appKey()))
			} else if posterPath != "" {
				thumbProxy = fmt.Sprintf("/v1/app/fs/stream?site_id=%s&path=%s&k=%s",
					url.QueryEscape(req.SiteID), url.QueryEscape(posterPath), url.QueryEscape(s.appKey()))
			} else if !isDir && (ext == "jpg" || ext == "jpeg" || ext == "png" || ext == "webp" || ext == "gif") {
				thumbProxy = fmt.Sprintf("/v1/app/fs/stream?site_id=%s&path=%s&k=%s",
					url.QueryEscape(req.SiteID), url.QueryEscape(fullPath), url.QueryEscape(s.appKey()))
			}

			items = append(items, map[string]any{
				"name":        nm,
				"path":        fullPath,
				"parent_path": dirPath,
				"is_dir":      isDir,
				"size":        sz,
				"modified":    modStr,
				"modified_ts": modUnix,
				"sign":        sign,
				"thumb":       thumb,
				"thumb_proxy": thumbProxy,
				"file_type":   int(mapFloat(im, "type")),
				"ext":         ext,
				"is_sidecar":  !isDir && isSidecarFileName(nm),
				"has_nfo":     nfoStems[stem],
				"poster_path": posterPath,
				"provider":    provider,
			})
			if req.SiteID != "" {
				indexed = append(indexed, db.IndexedFile{
					SiteID:     req.SiteID,
					DirPath:    dirPath,
					RemotePath: fullPath,
					Name:       nm,
					IsDir:      isDir,
					Size:       sz,
					Modified:   modUnix,
					Sign:       sign,
					Thumb:      thumb,
					FileType:   int(mapFloat(im, "type")),
					Provider:   provider,
					CanWrite:   canWrite,
				})
			}
		}
		if req.SiteID != "" {
			total, known := data["total"].(float64)
			complete := listed && known && req.Page <= 1 && total == float64(len(rawItems)) && len(indexed) == len(rawItems)
			if complete {
				err = s.Store.ReplaceDirIndexedFiles(r.Context(), req.SiteID, dirPath, indexed)
			} else if len(indexed) > 0 {
				err = s.Store.UpsertIndexedFiles(r.Context(), indexed)
			}
			if err != nil {
				s.logDiag("WARN", "Index", "directory update failed: "+err.Error())
			}
		}

		_ = json.NewEncoder(w).Encode(map[string]any{
			"path":      dirPath,
			"provider":  provider,
			"can_write": canWrite,
			"total":     int(mapFloat(data, "total")),
			"items":     items,
		})
	})

	// File Metadata / Direct Link
	s.mux.HandleFunc("/v1/app/fs/get", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			SiteID string `json:"site_id"`
			Path   string `json:"path"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		res, err := s.callOpenListJSON(r.Context(), req.SiteID, http.MethodPost, "/api/fs/get", map[string]any{
			"path": db.NormalizePath(req.Path),
		})
		if err != nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"error": err.Error()})
			return
		}
		baseURL, _ := s.resolveOpenListSession(req.SiteID, "", "")
		data, _ := res["data"].(map[string]any)
		sign := firstContainerString(data, "sign")
		shareURL := baseURL + "/d" + encodePathSegments(req.Path)
		if sign != "" {
			shareURL += "?sign=" + url.QueryEscape(sign)
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"data":      data,
			"share_url": shareURL,
			"stream_url": fmt.Sprintf("/v1/app/fs/stream?site_id=%s&path=%s&k=%s",
				url.QueryEscape(req.SiteID), url.QueryEscape(db.NormalizePath(req.Path)), url.QueryEscape(s.appKey())),
		})
	})

	// Thumbnail Proxy (avoids CORS / hotlink / referer blocking for Quark, 115, Aliyundrive)
	s.mux.HandleFunc("/v1/app/fs/thumb", func(w http.ResponseWriter, r *http.Request) {
		if !s.appQueryAuthorized(r) {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		targetURL := strings.TrimSpace(r.URL.Query().Get("url"))
		if targetURL == "" {
			http.Error(w, "url required", http.StatusBadRequest)
			return
		}
		upReq, err := http.NewRequestWithContext(r.Context(), http.MethodGet, targetURL, nil)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		upReq.Header.Set("User-Agent", photosBrowserUA)
		resp, err := photosDirectHTTP.Do(upReq)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		defer resp.Body.Close()
		if ct := resp.Header.Get("Content-Type"); ct != "" {
			w.Header().Set("Content-Type", ct)
		}
		w.Header().Set("Cache-Control", "public, max-age=86400")
		w.WriteHeader(resp.StatusCode)
		_, _ = io.Copy(w, io.LimitReader(resp.Body, 8<<20))
	})

	// Authenticated OpenList File Stream Proxy (Range-capable for inline image/text/audio/download)
	s.mux.HandleFunc("/v1/app/fs/stream", func(w http.ResponseWriter, r *http.Request) {
		if !s.appQueryAuthorized(r) {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		siteID := r.URL.Query().Get("site_id")
		remotePath := db.NormalizePath(r.URL.Query().Get("path"))
		res, err := s.callOpenListJSON(r.Context(), siteID, http.MethodPost, "/api/fs/get", map[string]any{"path": remotePath})
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		data, _ := res["data"].(map[string]any)
		rawURL := firstContainerString(data, "raw_url")
		if rawURL == "" {
			baseURL, _ := s.resolveOpenListSession(siteID, "", "")
			sign := firstContainerString(data, "sign")
			rawURL = baseURL + "/d" + encodePathSegments(remotePath)
			if sign != "" {
				rawURL += "?sign=" + url.QueryEscape(sign)
			}
		}
		upReq, err := http.NewRequestWithContext(r.Context(), r.Method, rawURL, nil)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		upReq.Header.Set("User-Agent", photosBrowserUA)
		if rng := r.Header.Get("Range"); rng != "" {
			upReq.Header.Set("Range", rng)
		}
		upResp, err := photosStreamHTTP.Do(upReq)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		defer upResp.Body.Close()
		for _, h := range []string{"Content-Type", "Content-Length", "Content-Range", "Accept-Ranges"} {
			if v := upResp.Header.Get(h); v != "" {
				w.Header().Set(h, v)
			}
		}
		if r.URL.Query().Get("download") == "1" {
			w.Header().Set("Content-Disposition", fmt.Sprintf("attachment; filename*=UTF-8''%s", url.PathEscape(path.Base(remotePath))))
		}
		w.WriteHeader(upResp.StatusCode)
		if r.Method != http.MethodHead {
			_, _ = io.Copy(w, upResp.Body)
		}
	})

	// File Ops: mkdir / rename / remove / move / copy / upload / search
	s.mux.HandleFunc("/v1/app/fs/mkdir", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			SiteID string `json:"site_id"`
			Path   string `json:"path"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		_, err := s.callOpenListJSON(r.Context(), req.SiteID, http.MethodPost, "/api/fs/mkdir", map[string]any{"path": db.NormalizePath(req.Path)})
		if err != nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error": err.Error()})
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
	})

	s.mux.HandleFunc("/v1/app/fs/rename", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			SiteID  string `json:"site_id"`
			Path    string `json:"path"`
			NewName string `json:"new_name"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		_, err := s.callOpenListJSON(r.Context(), req.SiteID, http.MethodPost, "/api/fs/rename", map[string]any{
			"path": db.NormalizePath(req.Path), "name": strings.TrimSpace(req.NewName),
		})
		if err != nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error": err.Error()})
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
	})

	s.mux.HandleFunc("/v1/app/fs/remove", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			SiteID string   `json:"site_id"`
			Dir    string   `json:"dir"`
			Names  []string `json:"names"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		_, err := s.callOpenListJSON(r.Context(), req.SiteID, http.MethodPost, "/api/fs/remove", map[string]any{
			"dir": db.NormalizePath(req.Dir), "names": req.Names,
		})
		if err != nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error": err.Error()})
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
	})

	handleMoveOrCopy := func(isMove bool) http.HandlerFunc {
		return func(w http.ResponseWriter, r *http.Request) {
			var req struct {
				SiteID string   `json:"site_id"`
				SrcDir string   `json:"src_dir"`
				DstDir string   `json:"dst_dir"`
				Names  []string `json:"names"`
			}
			if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			if len(req.Names) == 0 {
				_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error": "未选择文件"})
				return
			}
			srcDir := db.NormalizePath(req.SrcDir)
			dstDir := db.NormalizePath(req.DstDir)
			if req.SrcDir != srcDir || req.DstDir != dstDir {
				_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error": "来源或目标路径无效"})
				return
			}
			if err := validateBatchPaths(srcDir, dstDir, req.Names); err != nil {
				_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error": err.Error()})
				return
			}
			apiPath := "/api/fs/copy"
			if isMove {
				apiPath = "/api/fs/move"
			}
			reply, err := s.callOpenListJSON(r.Context(), req.SiteID, http.MethodPost, apiPath, map[string]any{
				"src_dir": srcDir, "dst_dir": dstDir, "names": req.Names,
			})
			if err == nil {
				_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "mode": "server_side"})
				return
			}
			if !isCrossStorageError(reply) {
				_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error": err.Error()})
				return
			}
			jobID := s.runCrossDriveCopyOrMove(req.SiteID, srcDir, dstDir, req.Names, isMove)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok":          true,
				"mode":        "cross_drive_stream",
				"transfer_id": jobID,
				"note":        "检测到跨网盘或服务端限制，已自动切换为后台流式中转任务",
			})
		}
	}
	s.mux.HandleFunc("/v1/app/fs/move", handleMoveOrCopy(true))
	s.mux.HandleFunc("/v1/app/fs/copy", handleMoveOrCopy(false))

	// Direct WebView File Upload (drag-and-drop & <input type="file"> on all 4 platforms!)
	s.mux.HandleFunc("/v1/app/fs/upload", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		siteID := r.URL.Query().Get("site_id")
		dstDir := db.NormalizePath(r.URL.Query().Get("dir"))
		fileName := strings.TrimSpace(r.URL.Query().Get("name"))
		if fileName == "" {
			http.Error(w, "name required", http.StatusBadRequest)
			return
		}
		baseURL, token := s.resolveOpenListSession(siteID, "", "")
		if baseURL == "" {
			http.Error(w, "openlist session not ready", http.StatusBadRequest)
			return
		}
		targetPath := db.NormalizePath(path.Join(dstDir, fileName))
		id := fmt.Sprintf("up-%d", s.app.transferSeq.Add(1))
		ctx, cancel := context.WithCancel(r.Context())
		defer cancel()
		job := &engineTransferJob{
			AppHostTransfer: AppHostTransfer{
				ID:         id,
				FileName:   fileName,
				RemotePath: targetPath,
				Direction:  "upload",
				Origin:     "网页直传",
				State:      "running",
				TotalBytes: max(int64(0), r.ContentLength),
				CanCancel:  true,
				Source:     "engine",
			},
			cancel: cancel,
		}
		s.addEngineTransfer(job)

		started := time.Now()
		pr := &progressReader{
			r: r.Body,
			onRead: func(n int64) {
				elapsed := time.Since(started).Seconds()
				s.app.mu.Lock()
				job.CompletedBytes += n
				if job.TotalBytes > 0 {
					job.ProgressPct = min(100.0, float64(job.CompletedBytes)/float64(job.TotalBytes)*100)
				}
				if elapsed > 0.2 {
					job.SpeedBps = int64(float64(job.CompletedBytes) / elapsed)
				}
				s.app.mu.Unlock()
			},
		}
		upReq, err := http.NewRequestWithContext(ctx, http.MethodPut, baseURL+"/api/fs/put", pr)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		upReq.Header.Set("Authorization", token)
		upReq.Header.Set("File-Path", url.PathEscape(targetPath))
		if r.ContentLength > 0 {
			upReq.ContentLength = r.ContentLength
		}
		streamHTTP := &http.Client{Timeout: 0, Transport: &http.Transport{Proxy: proxyUnlessLocalhostOrLAN}}
		upResp, err := streamHTTP.Do(upReq)
		if err != nil {
			s.app.mu.Lock()
			job.State = "failed"
			job.Error = err.Error()
			job.CanCancel = false
			s.app.mu.Unlock()
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error": err.Error()})
			return
		}
		defer upResp.Body.Close()
		raw, _ := io.ReadAll(io.LimitReader(upResp.Body, 65536))
		var parsed map[string]any
		_ = json.Unmarshal(raw, &parsed)
		if c, ok := parsed["code"].(float64); ok && int(c) != 200 {
			errMsg := firstContainerString(parsed, "message")
			s.app.mu.Lock()
			job.State = "failed"
			job.Error = errMsg
			job.CanCancel = false
			s.app.mu.Unlock()
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error": errMsg})
			return
		}
		s.app.mu.Lock()
		job.State = "completed"
		job.ProgressPct = 100
		job.CanCancel = false
		s.app.mu.Unlock()
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "path": targetPath})
	})

	// Global + Instant Local SQLite Search
	s.mux.HandleFunc("/v1/app/fs/search", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			SiteID string `json:"site_id"`
			Query  string `json:"query"`
			Parent string `json:"parent"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		q := strings.TrimSpace(req.Query)
		if q == "" {
			_ = json.NewEncoder(w).Encode(map[string]any{"items": []any{}})
			return
		}
		seen := map[string]bool{}
		var results []map[string]any

		// 1. Instant local SQLite index results
		if localHits, err := s.Store.SearchIndexedFiles(r.Context(), req.SiteID, q, 100); err == nil {
			for _, f := range localHits {
				if seen[f.RemotePath] {
					continue
				}
				seen[f.RemotePath] = true
				results = append(results, map[string]any{
					"name":        f.Name,
					"path":        f.RemotePath,
					"parent_path": f.DirPath,
					"is_dir":      f.IsDir,
					"size":        f.Size,
					"sign":        f.Sign,
					"ext":         strings.TrimPrefix(strings.ToLower(path.Ext(f.Name)), "."),
					"source":      "local_index",
				})
			}
		}

		// 2. Live OpenList /api/fs/search results (if OpenList index is enabled)
		if res, err := s.callOpenListJSON(r.Context(), req.SiteID, http.MethodPost, "/api/fs/search", map[string]any{
			"parent": db.NormalizePath(req.Parent), "keywords": q, "scope": 0, "page": 1, "per_page": 80,
		}); err == nil {
			if data, ok := res["data"].(map[string]any); ok {
				if content, ok := data["content"].([]any); ok {
					for _, it := range content {
						im, ok := it.(map[string]any)
						if !ok {
							continue
						}
						parent := db.NormalizePath(firstContainerString(im, "parent"))
						nm := firstContainerString(im, "name")
						fp := db.NormalizePath(path.Join(parent, nm))
						if seen[fp] {
							continue
						}
						seen[fp] = true
						isDir, _ := im["is_dir"].(bool)
						results = append(results, map[string]any{
							"name":        nm,
							"path":        fp,
							"parent_path": parent,
							"is_dir":      isDir,
							"size":        mapInt64(im, "size"),
							"ext":         strings.TrimPrefix(strings.ToLower(path.Ext(nm)), "."),
							"source":      "openlist_search",
						})
					}
				}
			}
		}
		if results == nil {
			results = []map[string]any{}
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"items": results})
	})

	// Unified Transfer Queue Actions
	s.mux.HandleFunc("/v1/app/transfers/action", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			Action string `json:"action"` // cancel | clear_completed
			ID     string `json:"id"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		s.app.mu.Lock()
		switch req.Action {
		case "cancel":
			for _, t := range s.app.transfers {
				if t.ID == req.ID {
					if t.cancel != nil {
						t.cancel()
					}
					t.State = "failed"
					t.Error = "已取消"
					t.CanCancel = false
				}
			}
		case "clear_completed":
			kept := make([]*engineTransferJob, 0, len(s.app.transfers))
			for _, t := range s.app.transfers {
				if t.State == "running" || t.State == "queued" {
					kept = append(kept, t)
				}
			}
			s.app.transfers = kept
		}
		s.app.mu.Unlock()
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
	})

	// OpenList Native Admin API Proxy
	s.mux.HandleFunc("/v1/app/admin/storages", func(w http.ResponseWriter, r *http.Request) {
		siteID := r.URL.Query().Get("site_id")
		res, err := s.callOpenListJSON(r.Context(), siteID, http.MethodGet, "/api/admin/storage/list?page=1&per_page=200", nil)
		if err != nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"storages": []any{}, "error": err.Error()})
			return
		}
		data, _ := res["data"].(map[string]any)
		content, _ := data["content"].([]any)
		if content == nil {
			content = []any{}
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"storages": content})
	})

	s.mux.HandleFunc("/v1/app/admin/storage/action", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			SiteID  string         `json:"site_id"`
			Action  string         `json:"action"` // enable | disable | delete | reload_all | fix_quark
			ID      int64          `json:"id"`
			Storage map[string]any `json:"storage"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		var err error
		switch req.Action {
		case "enable":
			_, err = s.callOpenListJSON(r.Context(), req.SiteID, http.MethodPost, fmt.Sprintf("/api/admin/storage/enable?id=%d", req.ID), nil)
		case "disable":
			_, err = s.callOpenListJSON(r.Context(), req.SiteID, http.MethodPost, fmt.Sprintf("/api/admin/storage/disable?id=%d", req.ID), nil)
		case "delete":
			_, err = s.callOpenListJSON(r.Context(), req.SiteID, http.MethodPost, fmt.Sprintf("/api/admin/storage/delete?id=%d", req.ID), nil)
		case "reload_all":
			_, err = s.callOpenListJSON(r.Context(), req.SiteID, http.MethodPost, "/api/admin/storage/load_all", nil)
		case "fix_quark":
			if req.Storage != nil {
				req.Storage["web_proxy"] = true
				req.Storage["webdav_policy"] = "native_proxy"
				_, err = s.callOpenListJSON(r.Context(), req.SiteID, http.MethodPost, "/api/admin/storage/update", req.Storage)
			} else {
				err = fmt.Errorf("missing storage object")
			}
		default:
			err = fmt.Errorf("unsupported storage action: %s", req.Action)
		}
		if err != nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error": err.Error()})
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
	})

	s.mux.HandleFunc("/v1/app/admin/users", func(w http.ResponseWriter, r *http.Request) {
		siteID := r.URL.Query().Get("site_id")
		res, err := s.callOpenListJSON(r.Context(), siteID, http.MethodGet, "/api/admin/user/list", nil)
		if err != nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"users": []any{}, "error": err.Error()})
			return
		}
		data, _ := res["data"].(map[string]any)
		content, _ := data["content"].([]any)
		if content == nil {
			content = []any{}
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"users": content})
	})

	s.mux.HandleFunc("/v1/app/admin/user/fix-webdav", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			SiteID string         `json:"site_id"`
			User   map[string]any `json:"user"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		if req.User == nil {
			http.Error(w, "user required", http.StatusBadRequest)
			return
		}
		perm := int(mapFloat(req.User, "permission"))
		req.User["permission"] = perm | 0x3FF
		_, err := s.callOpenListJSON(r.Context(), req.SiteID, http.MethodPost, "/api/admin/user/update", req.User)
		if err != nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error": err.Error()})
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
	})

	// App Preferences (synced in SQLite + Config Bundle)
	s.mux.HandleFunc("/v1/app/prefs", func(w http.ResponseWriter, r *http.Request) {
		switch r.Method {
		case http.MethodGet:
			prefs, _ := s.Store.GetAppPrefs(r.Context())
			_ = json.NewEncoder(w).Encode(map[string]any{"prefs": prefs})
		case http.MethodPost:
			var req map[string]string
			if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			if err := s.Store.SetAppPrefsBulk(r.Context(), req); err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
		default:
			w.WriteHeader(http.StatusMethodNotAllowed)
		}
	})

	// Right-click any cloud folder -> Add straight to Cinema / Photos / Music / Books!
	s.mux.HandleFunc("/v1/app/add-to-hub", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		var req struct {
			SiteID   string `json:"site_id"`
			RootPath string `json:"root_path"`
			Kind     string `json:"kind"` // movie | tv | anime | video_personal | photos | music | books
			Label    string `json:"label"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		rp := db.NormalizePath(req.RootPath)
		lbl := strings.TrimSpace(req.Label)
		if lbl == "" {
			lbl = path.Base(rp)
			if lbl == "/" || lbl == "." {
				lbl = "根目录"
			}
		}
		provider := "local"
		switch req.Kind {
		case "movie", "tv":
			provider = "tmdb"
		case "anime":
			provider = "bangumi"
		}
		sc := db.LibraryScope{
			ScopeID:        deterministicScopeID(req.SiteID, req.Kind, rp),
			SiteID:         req.SiteID,
			RootPath:       rp,
			Kind:           req.Kind,
			ScrapeProvider: provider,
			WritebackNfo:   true,
			Label:          lbl,
			CreatedAt:      float64(time.Now().Unix()),
		}
		if err := s.localLibrary().UpsertScope(r.Context(), sc); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "scope": sc})
	})
}
