package syncmeta

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
)

// CloudSyncRequest defines one synchronization pass against an OpenList instance's `/.glass/` folder.
type CloudSyncRequest struct {
	SiteID string `json:"site_id,omitempty"`
	OpenListBaseURL string     `json:"openlist_base_url"`
	OpenListToken   string     `json:"openlist_token"`
	Config          SyncConfig `json:"config"`
}

type CloudSyncSummary struct {
	DeviceID         string       `json:"device_id"`
	CloudRoot        string       `json:"cloud_root"`
	PushedCount      int          `json:"pushed_count"`
	PushedEndSeq     int64        `json:"pushed_end_seq"`
	PushedCloudPath  string       `json:"pushed_cloud_path,omitempty"`
	PeerReports      []PullReport `json:"peer_reports"`
	CompletedAtUnix  int64        `json:"completed_at_unix"`
}

// CloudRunner executes serverless push + pull cycles against OpenList `/api/fs/*` APIs
// and optionally runs a background periodic ticker with offline retry resilience.
type CloudRunner struct {
	cycle sync.Mutex
	Client *http.Client
	mu     sync.Mutex
	cancel context.CancelFunc
	last   *CloudSyncSummary
	lastErr string
}

func NewCloudRunner() *CloudRunner {
	return &CloudRunner{Client: &http.Client{Timeout: 25 * time.Second}}
}

func (r *CloudRunner) Status() (last *CloudSyncSummary, lastErr string, running bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.last, r.lastErr, r.cancel != nil
}

func (r *CloudRunner) StartPeriodic(st *db.Store, req CloudSyncRequest, interval time.Duration) {
	if interval < 15*time.Second {
		interval = 60 * time.Second
	}
	ctx, cancel := context.WithCancel(context.Background())
	r.mu.Lock()
	if r.cancel != nil {
		r.cancel()
	}
	r.cancel = cancel
	r.mu.Unlock()

	go func() {
		ticker := time.NewTicker(interval)
		defer ticker.Stop()
		for {
			_, _ = r.RunOnce(ctx, st, req)

			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
			}
		}
	}()
}

func (r *CloudRunner) StopPeriodic() {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.cancel != nil {
		r.cancel()
		r.cancel = nil
	}
}

func (r *CloudRunner) RunOnce(ctx context.Context, st *db.Store, req CloudSyncRequest) (CloudSyncSummary, error) {
	// Both manual runs and the periodic worker own the same outbox cursor.
	r.cycle.Lock()
	defer r.cycle.Unlock()
	if err := ctx.Err(); err != nil { return CloudSyncSummary{}, err }
	result, err := r.run(ctx, st, req)
	r.mu.Lock()
	defer r.mu.Unlock()
	if err != nil {
		r.lastErr = err.Error()
	} else {
		result.CompletedAtUnix = time.Now().Unix()
		r.last = &result
		r.lastErr = ""
	}
	return result, err
}

func (r *CloudRunner) run(ctx context.Context, st *db.Store, req CloudSyncRequest) (CloudSyncSummary, error) {
	base := strings.TrimRight(strings.TrimSpace(req.OpenListBaseURL), "/")
	if u, err := url.Parse(base); err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Hostname() == "" {
		return CloudSyncSummary{}, fmt.Errorf("invalid OpenList sync endpoint")
	}
	if base == "" {
		return CloudSyncSummary{}, fmt.Errorf("missing openlist_base_url")
	}
	cfg := req.Config
	if req.SiteID != "" {
		cfg.SiteID = req.SiteID
	}
	if cfg.CloudRoot == "" {
		cfg.CloudRoot = "/.glass"
	}
	cfg.CloudRoot = db.NormalizePath(cfg.CloudRoot)
	if cfg.DeviceID == "" {
		cfg.DeviceID = "local-device"
	}

	devSeg := sanitizeSegment(cfg.DeviceID)
	changesRoot := cfg.CloudRoot + "/changes"
	myChangesDir := changesRoot + "/" + devSeg
	thumbsDir := cfg.CloudRoot + "/thumbs"

	// 1. Ensure `.glass/` hierarchy exists on OpenList
	for _, dir := range []string{cfg.CloudRoot, changesRoot, myChangesDir, thumbsDir} {
		_ = r.openlistMkdir(ctx, base, req.OpenListToken, dir)
	}

	// 2. Upload manifest.json
	if manifestBytes, err := json.MarshalIndent(BuildManifest(), "", "  "); err == nil {
		_ = r.openlistPut(ctx, base, req.OpenListToken, cfg.CloudRoot+"/manifest.json", manifestBytes)
	}

	summary := CloudSyncSummary{
		DeviceID:        cfg.DeviceID,
		CloudRoot:       cfg.CloudRoot,
		CompletedAtUnix: time.Now().Unix(),
	}

	// 3. PUSH local outbox deltas since last pushed seq
	pushKey := checkpoint(cfg, "__self_pushed__:"+cfg.DeviceID)
	lastPushed, err := st.GetPeerSeq(ctx, pushKey)
	if err != nil { return summary, err }
	deltaBytes, endSeq, count, err := ExportDeltaJSONL(ctx, st, cfg, lastPushed, 1000)
	if err != nil {
		return summary, fmt.Errorf("export delta: %w", err)
	}
	if count > 0 && len(deltaBytes) > 0 {
		cloudPath := DeltaCloudPath(cfg.CloudRoot, cfg.DeviceID, endSeq)
		if err := r.openlistPut(ctx, base, req.OpenListToken, cloudPath, deltaBytes); err != nil {
			return summary, fmt.Errorf("upload delta %s: %w", cloudPath, err)
		}
		summary.PushedCount = count
		summary.PushedEndSeq = endSeq
		summary.PushedCloudPath = cloudPath
	}

	// A full batch may contain only disabled entities. Do not get stuck on it.
	if endSeq > lastPushed {
		if err := st.SetPeerSeq(ctx, pushKey, endSeq); err != nil { return summary, err }
	}

	// 4. PULL peer device delta files (`/.glass/changes/<peer_device_id>/*.jsonl`)
	peerDirs, err := r.openlistList(ctx, base, req.OpenListToken, changesRoot)
	if err != nil {
		return summary, fmt.Errorf("list peer dirs: %w", err)
	}
	for _, entry := range peerDirs {
		if !entry.IsDir || entry.Name == devSeg || entry.Name == "" {
			continue
		}
		peerID := entry.Name
		peerLastSeq, err := st.GetPeerSeq(ctx, checkpoint(cfg, peerID))
		if err != nil { return summary, err }
		files, err := r.openlistList(ctx, base, req.OpenListToken, changesRoot+"/"+peerID)
		if err != nil {
			return summary, fmt.Errorf("list peer changes: %w", err)
		}
		type seqFile struct {
			seq  int64
			name string
			sign string
		}
		var pending []seqFile
		for _, f := range files {
			if f.IsDir || !strings.HasSuffix(f.Name, ".jsonl") {
				continue
			}
			seqStr := strings.TrimSuffix(f.Name, ".jsonl")
			seq, err := strconv.ParseInt(seqStr, 10, 64)
			if err != nil || seq <= peerLastSeq {
				continue
			}
			pending = append(pending, seqFile{seq: seq, name: f.Name, sign: f.Sign})
		}
		sort.Slice(pending, func(i, j int) bool { return pending[i].seq < pending[j].seq })

		aggReport := PullReport{PeerDeviceID: peerID, NewLastSeq: peerLastSeq}
		for _, pf := range pending {
			remoteFile := changesRoot + "/" + peerID + "/" + pf.name
			raw, err := r.openlistDownload(ctx, base, req.OpenListToken, remoteFile, pf.sign)
			if err != nil {
				return summary, fmt.Errorf("read peer change %s: %w", pf.name, err)
			}
			rep, err := ApplyPeerDeltaJSONL(ctx, st, cfg, peerID, raw)
			if err != nil {
				return summary, fmt.Errorf("read peer change %s: %w", pf.name, err)
			}
			aggReport.Applied += rep.Applied
			aggReport.SkippedOlder += rep.SkippedOlder
			aggReport.SkippedScope += rep.SkippedScope
			aggReport.ConflictsResolved += rep.ConflictsResolved
			if rep.NewLastSeq > aggReport.NewLastSeq {
				aggReport.NewLastSeq = rep.NewLastSeq
			}
		}
		if len(pending) > 0 {
			summary.PeerReports = append(summary.PeerReports, aggReport)
		}
	}

	return summary, nil
}

type openlistEntry struct {
	Name  string `json:"name"`
	IsDir bool   `json:"is_dir"`
	Sign  string `json:"sign"`
}

func (r *CloudRunner) openlistMkdir(ctx context.Context, base, token, path string) error {
	body, _ := json.Marshal(map[string]string{"path": db.NormalizePath(path)})
	req, _ := http.NewRequestWithContext(ctx, http.MethodPost, base+"/api/fs/mkdir", bytes.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	if token != "" {
		req.Header.Set("Authorization", token)
	}
	resp, err := r.Client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	return nil
}

func (r *CloudRunner) openlistPut(ctx context.Context, base, token, remotePath string, data []byte) error {
	req, _ := http.NewRequestWithContext(ctx, http.MethodPut, base+"/api/fs/put", bytes.NewReader(data))
	req.Header.Set("File-Path", url.PathEscape(db.NormalizePath(remotePath)))
	req.Header.Set("As-Task", "false")
	req.Header.Set("Content-Length", strconv.Itoa(len(data)))
	if token != "" {
		req.Header.Set("Authorization", token)
	}
	resp, err := r.Client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode >= 300 {
		return fmt.Errorf("put %s HTTP %d", remotePath, resp.StatusCode)
	}
	var env struct {
		Code    int    `json:"code"`
		Message string `json:"message"`
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 64*1024))
	if err != nil { return err }
	if err := json.Unmarshal(raw, &env); err != nil || env.Code != 200 {
		return fmt.Errorf("put %s api code %d: %s", remotePath, env.Code, env.Message)
	}
	return nil
}

func (r *CloudRunner) openlistList(ctx context.Context, base, token, dirPath string) ([]openlistEntry, error) {
	var result []openlistEntry
	for page := 1; ; page++ {
		items, total, err := r.listPage(ctx, base, token, dirPath, page)
		if err != nil { return nil, err }
		result = append(result, items...)
		if total <= len(result) { return result, nil }
		if len(items) == 0 { return nil, fmt.Errorf("incomplete peer listing: %d/%d", len(result), total) }
	}
}

func (r *CloudRunner) listPage(ctx context.Context, base, token, dirPath string, page int) ([]openlistEntry, int, error) {
	body, _ := json.Marshal(map[string]any{"path": db.NormalizePath(dirPath), "page": page, "per_page": 500, "refresh": true})
	req, _ := http.NewRequestWithContext(ctx, http.MethodPost, base+"/api/fs/list", bytes.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	if token != "" {
		req.Header.Set("Authorization", token)
	}
	resp, err := r.Client.Do(req)
	if err != nil {
		return nil, 0, err
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 2*1024*1024))
	var env struct {
		Code int `json:"code"`
		Data struct {
			Total int `json:"total"`
			Content []openlistEntry `json:"content"`
		} `json:"data"`
	}
	if err := json.Unmarshal(raw, &env); err != nil {
		return nil, 0, err
	}
	if env.Code != 200 {
		return nil, 0, fmt.Errorf("list %s code %d", dirPath, env.Code)
	}
	return env.Data.Content, env.Data.Total, nil
}

func (r *CloudRunner) openlistDownload(ctx context.Context, base, token, remotePath, sign string) ([]byte, error) {
	u := base + "/p" + db.NormalizePath(remotePath) + "?d=1"
	if sign != "" {
		u += "&sign=" + url.QueryEscape(sign)
	}
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
	if token != "" {
		req.Header.Set("Authorization", token)
	}
	resp, err := r.Client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return nil, fmt.Errorf("download %s HTTP %d", remotePath, resp.StatusCode)
	}
	const limit = 16 << 20
	raw, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	if err != nil { return nil, err }
	if len(raw) > limit { return nil, fmt.Errorf("delta exceeds 16 MiB") }
	return raw, nil
}
