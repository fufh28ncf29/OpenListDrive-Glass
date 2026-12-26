package api

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/cookiejar"
	"net/url"
	"path"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
)

// Persistent DSM & qBittorrent session pool — eliminates manual "click connect every time" friction!
type dsmLiveSession struct {
	DeviceID   string
	BaseURL    string
	RouteKind  string // lan | tailscale | quickconnect
	SID        string
	SynoToken  string
	UpdatedAt  time.Time
	Client     *http.Client
	LastError  string
}

type qbLiveSession struct {
	BaseURL   string
	Client    *http.Client
	UpdatedAt time.Time
}

type nasSessionManager struct {
	mu          sync.RWMutex
	dsmSessions map[string]*dsmLiveSession
	qbSessions  map[string]*qbLiveSession
}

func newNasSessionManager() *nasSessionManager {
	return &nasSessionManager{
		dsmSessions: map[string]*dsmLiveSession{},
		qbSessions:  map[string]*qbLiveSession{},
	}
}

func newNasHTTPClient(timeout time.Duration, followRedirects bool) *http.Client {
	jar, _ := cookiejar.New(nil)
	c := &http.Client{
		Timeout: timeout,
		Jar:     jar,
		Transport: &http.Transport{
			Proxy: proxyUnlessLocalhostOrLAN,
			TLSClientConfig: &tls.Config{
				// Personal LAN/Tailscale Synology NAS often uses self-signed DSM certificates
				InsecureSkipVerify: true, //nolint:gosec
			},
			MaxIdleConns:          24,
			MaxIdleConnsPerHost:   12,
			IdleConnTimeout:       60 * time.Second,
			ResponseHeaderTimeout: 20 * time.Second,
		},
	}
	if !followRedirects {
		// Prevent credential/SID leaking or stripping on redirects during video Range proxy
		c.CheckRedirect = func(req *http.Request, via []*http.Request) error {
			return http.ErrUseLastResponse
		}
	}
	return c
}

func normalizeNasURL(raw string, preferHTTPS bool) string {
	s := strings.TrimRight(strings.TrimSpace(raw), "/")
	if s == "" {
		return ""
	}
	if !strings.Contains(s, "://") {
		if preferHTTPS {
			s = "https://" + s
		} else {
			s = "http://" + s
		}
	}
	return s
}

func resolveQuickConnectURL(ctx context.Context, qcID string) string {
	qcID = strings.TrimSpace(qcID)
	if qcID == "" {
		return ""
	}
	reqBody, _ := json.Marshal([]map[string]any{
		{
			"version":   1,
			"id":        "dsm_portal_https",
			"serverID":  qcID,
			"command":   "get_server_info",
			"stop_when": "true",
		},
	})
	client := newNasHTTPClient(8*time.Second, true)
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, "https://global.quickconnect.to/Serv.php", bytes.NewReader(reqBody))
	if err != nil {
		return ""
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := client.Do(req)
	if err != nil {
		return ""
	}
	defer resp.Body.Close()
	var arr []map[string]any
	if err := json.NewDecoder(resp.Body).Decode(&arr); err != nil || len(arr) == 0 {
		return ""
	}
	srv, _ := arr[0]["server"].(map[string]any)
	svc, _ := arr[0]["service"].(map[string]any)
	port := 5000
	if p, ok := svc["port"].(float64); ok && p > 0 {
		port = int(p)
	}
	if ext, ok := srv["external"].(map[string]any); ok {
		if ip, _ := ext["ip"].(string); ip != "" {
			scheme := "http"
			if port == 5001 || port == 443 {
				scheme = "https"
			}
			return fmt.Sprintf("%s://%s:%d", scheme, ip, port)
		}
	}
	if relay, ok := svc["relay_dn"].(string); ok && relay != "" {
		return "https://" + relay
	}
	return fmt.Sprintf("https://%s.quickconnect.to", qcID)
}

func (m *nasSessionManager) invalidateDSM(deviceID string) {
	m.mu.Lock()
	delete(m.dsmSessions, deviceID)
	m.mu.Unlock()
}

func (m *nasSessionManager) ensureDSMSession(ctx context.Context, dev db.NasDeviceRow, force bool) (*dsmLiveSession, error) {
	if !force {
		m.mu.RLock()
		if sess, ok := m.dsmSessions[dev.DeviceID]; ok && sess.SID != "" && time.Since(sess.UpdatedAt) < 25*time.Minute {
			m.mu.RUnlock()
			return sess, nil
		}
		m.mu.RUnlock()
	}

	type candidate struct {
		kind string
		base string
	}
	var candidates []candidate
	if u := normalizeNasURL(dev.DsmLanURL, false); u != "" {
		candidates = append(candidates, candidate{kind: "lan", base: u})
	}
	if u := normalizeNasURL(dev.DsmTailscaleURL, false); u != "" {
		candidates = append(candidates, candidate{kind: "tailscale", base: u})
	}
	if strings.TrimSpace(dev.DsmQuickConnectID) != "" {
		if u := resolveQuickConnectURL(ctx, dev.DsmQuickConnectID); u != "" {
			candidates = append(candidates, candidate{kind: "quickconnect", base: u})
		}
	}
	if len(candidates) == 0 {
		return nil, fmt.Errorf("未配置群晖 DSM 访问地址（请填写局域网 IP、Tailscale 或 QuickConnect ID）")
	}

	var lastErr error
	for _, cand := range candidates {
		client := newNasHTTPClient(14*time.Second, true)
		params := url.Values{}
		params.Set("api", "SYNO.API.Auth")
		params.Set("version", "6")
		params.Set("method", "login")
		params.Set("account", strings.TrimSpace(dev.DsmUsername))
		params.Set("passwd", dev.DsmPassword)
		params.Set("session", "OpenListDriveGlass")
		params.Set("format", "sid")
		params.Set("enable_syno_token", "yes")

		loginURL := cand.base + "/webapi/entry.cgi?" + params.Encode()
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, loginURL, nil)
		if err != nil {
			lastErr = err
			continue
		}
		resp, err := client.Do(req)
		if err != nil {
			lastErr = err
			continue
		}
		bodyBytes, _ := io.ReadAll(io.LimitReader(resp.Body, 2<<20))
		resp.Body.Close()

		var parsed struct {
			Success bool `json:"success"`
			Data    struct {
				SID       string `json:"sid"`
				SynoToken string `json:"synotoken"`
			} `json:"data"`
			Error struct {
				Code int `json:"code"`
			} `json:"error"`
		}
		if err := json.Unmarshal(bodyBytes, &parsed); err != nil {
			lastErr = fmt.Errorf("DSM 响应异常 (%s): %w", cand.base, err)
			continue
		}
		if !parsed.Success || parsed.Data.SID == "" {
			lastErr = fmt.Errorf("DSM 登录失败 (code=%d, route=%s)", parsed.Error.Code, cand.kind)
			continue
		}

		sess := &dsmLiveSession{
			DeviceID:  dev.DeviceID,
			BaseURL:   cand.base,
			RouteKind: cand.kind,
			SID:       parsed.Data.SID,
			SynoToken: parsed.Data.SynoToken,
			UpdatedAt: time.Now(),
			Client:    client,
		}
		m.mu.Lock()
		m.dsmSessions[dev.DeviceID] = sess
		m.mu.Unlock()
		return sess, nil
	}
	if lastErr == nil {
		lastErr = fmt.Errorf("无法连接到群晖 DSM")
	}
	return nil, lastErr
}

func (m *nasSessionManager) callDSM(ctx context.Context, dev db.NasDeviceRow, cgiPath string, params url.Values) (map[string]any, *dsmLiveSession, error) {
	if cgiPath == "" {
		cgiPath = "/webapi/entry.cgi"
	}
	for attempt := 0; attempt < 2; attempt++ {
		sess, err := m.ensureDSMSession(ctx, dev, attempt == 1)
		if err != nil {
			return nil, nil, err
		}
		q := url.Values{}
		for k, vs := range params {
			for _, v := range vs {
				q.Add(k, v)
			}
		}
		q.Set("_sid", sess.SID)
		if sess.SynoToken != "" {
			q.Set("SynoToken", sess.SynoToken)
		}
		endpoint := sess.BaseURL + cgiPath + "?" + q.Encode()
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
		if err != nil {
			return nil, sess, err
		}
		if sess.SynoToken != "" {
			req.Header.Set("X-SYNO-TOKEN", sess.SynoToken)
		}
		resp, err := sess.Client.Do(req)
		if err != nil {
			if attempt == 0 {
				m.invalidateDSM(dev.DeviceID)
				continue
			}
			return nil, sess, err
		}
		raw, _ := io.ReadAll(io.LimitReader(resp.Body, 16<<20))
		resp.Body.Close()

		var parsed map[string]any
		if err := json.Unmarshal(raw, &parsed); err != nil {
			return nil, sess, fmt.Errorf("DSM JSON 解析失败: %w", err)
		}
		if ok, _ := parsed["success"].(bool); !ok {
			code := 0
			if errMap, ok := parsed["error"].(map[string]any); ok {
				if f, ok := errMap["code"].(float64); ok {
					code = int(f)
				}
			}
			// Session expired or token invalid -> transparently relogin once!
			if attempt == 0 && (code == 105 || code == 106 || code == 107 || code == 119 || code == 120) {
				m.invalidateDSM(dev.DeviceID)
				continue
			}
			return parsed, sess, fmt.Errorf("DSM API error code %d (%s)", code, params.Get("api"))
		}
		sess.UpdatedAt = time.Now()
		return parsed, sess, nil
	}
	return nil, nil, fmt.Errorf("DSM 请求重试失败")
}

// --- LanStash-ported Container Manager Log Field Parsers ---
// Preserves upstream LanStash (yuangy1995/dsm-native-client) DsmRepository.ContainerManager.Private.cs logic.

func firstContainerString(m map[string]any, keys ...string) string {
	for _, k := range keys {
		if v, ok := m[k]; ok && v != nil {
			switch t := v.(type) {
			case string:
				if s := strings.TrimSpace(t); s != "" {
					return s
				}
			case float64:
				if t != 0 {
					return strconv.FormatInt(int64(t), 10)
				}
			}
		}
	}
	return ""
}

func parseServiceEventLevel(raw any) string {
	switch v := raw.(type) {
	case float64:
		switch int(v) {
		case 0:
			return "info"
		case 1:
			return "warn"
		case 2, 3:
			return "error"
		default:
			return "info"
		}
	case string:
		s := strings.ToLower(strings.TrimSpace(v))
		switch s {
		case "err", "error", "fatal", "stderr", "2", "3":
			return "error"
		case "warn", "warning", "1":
			return "warn"
		default:
			return "info"
		}
	default:
		return "info"
	}
}

func activityText(m map[string]any) string {
	msg := firstContainerString(m, "text", "msg", "message", "log", "content", "stdout", "stderr", "event", "descr")
	if msg != "" {
		return msg
	}
	if b, err := json.Marshal(m); err == nil {
		return string(b)
	}
	return ""
}

func mapFloat(m map[string]any, key string) float64 {
	if v, ok := m[key].(float64); ok {
		return v
	}
	if s, ok := m[key].(string); ok {
		f, _ := strconv.ParseFloat(s, 64)
		return f
	}
	return 0
}

func mapInt64(m map[string]any, key string) int64 {
	return int64(mapFloat(m, key))
}

func (m *nasSessionManager) ensureQBSession(ctx context.Context, dev db.NasDeviceRow) (*qbLiveSession, error) {
	m.mu.RLock()
	if sess, ok := m.qbSessions[dev.DeviceID]; ok && time.Since(sess.UpdatedAt) < 15*time.Minute {
		m.mu.RUnlock()
		return sess, nil
	}
	m.mu.RUnlock()

	var bases []string
	if u := normalizeNasURL(dev.QbLanURL, false); u != "" {
		bases = append(bases, u)
	}
	if u := normalizeNasURL(dev.QbTailscaleURL, false); u != "" {
		bases = append(bases, u)
	}
	if len(bases) == 0 {
		return nil, fmt.Errorf("未配置 qBittorrent 地址（例如 http://192.168.0.2:8080）")
	}

	var lastErr error
	for _, base := range bases {
		client := newNasHTTPClient(10*time.Second, true)
		// 1. Try passwordless LAN bypass FIRST (user runs qBittorrent on LAN without password!)
		probeReq, _ := http.NewRequestWithContext(ctx, http.MethodGet, base+"/api/v2/app/version", nil)
		probeResp, err := client.Do(probeReq)
		if err != nil {
			lastErr = err
			continue
		}
		probeResp.Body.Close()

		if probeResp.StatusCode == http.StatusOK {
			sess := &qbLiveSession{BaseURL: base, Client: client, UpdatedAt: time.Now()}
			m.mu.Lock()
			m.qbSessions[dev.DeviceID] = sess
			m.mu.Unlock()
			return sess, nil
		}

		// 2. If 403 Forbidden, authenticate with username/password
		form := url.Values{}
		form.Set("username", strings.TrimSpace(dev.QbUsername))
		form.Set("password", dev.QbPassword)
		loginReq, _ := http.NewRequestWithContext(ctx, http.MethodPost, base+"/api/v2/auth/login", strings.NewReader(form.Encode()))
		loginReq.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		loginReq.Header.Set("Referer", base)
		loginResp, err := client.Do(loginReq)
		if err != nil {
			lastErr = err
			continue
		}
		body, _ := io.ReadAll(io.LimitReader(loginResp.Body, 4096))
		loginResp.Body.Close()
		if loginResp.StatusCode == http.StatusOK && strings.Contains(strings.ToLower(string(body)), "ok") {
			sess := &qbLiveSession{BaseURL: base, Client: client, UpdatedAt: time.Now()}
			m.mu.Lock()
			m.qbSessions[dev.DeviceID] = sess
			m.mu.Unlock()
			return sess, nil
		}
		lastErr = fmt.Errorf("qBittorrent 认证失败 (%s: %s)", base, strings.TrimSpace(string(body)))
	}
	return nil, lastErr
}

func (s *Server) resolveNasDevice(ctx context.Context, deviceID string) (*db.NasDeviceRow, error) {
	if strings.TrimSpace(deviceID) != "" {
		if d, err := s.Store.GetNasDevice(ctx, deviceID); err == nil && d != nil {
			return d, nil
		}
	}
	list, err := s.Store.ListNasDevices(ctx)
	if err != nil {
		return nil, err
	}
	if len(list) == 0 {
		return nil, fmt.Errorf("尚未添加群晖 NAS 或下载器设备")
	}
	return &list[0], nil
}

func (s *Server) registerAppNas() {
	if s.nas == nil {
		s.nas = newNasSessionManager()
	}

	// Device CRUD
	s.mux.HandleFunc("/v1/app/nas/devices", func(w http.ResponseWriter, r *http.Request) {
		ctx := r.Context()
		switch r.Method {
		case http.MethodGet:
			devs, err := s.Store.ListNasDevices(ctx)
			if err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			// Mask plaintext passwords in GET responses while exposing boolean flags
			type safeDevice struct {
				db.NasDeviceRow
				HasDsmPassword bool `json:"has_dsm_password"`
				HasQbPassword  bool `json:"has_qb_password"`
				HasAria2Secret bool `json:"has_aria2_secret"`
			}
			out := make([]safeDevice, 0, len(devs))
			for _, d := range devs {
				sd := safeDevice{
					NasDeviceRow:   d,
					HasDsmPassword: d.DsmPassword != "",
					HasQbPassword:  d.QbPassword != "",
					HasAria2Secret: d.Aria2Secret != "",
				}
				sd.DsmPassword = ""
				sd.QbPassword = ""
				sd.Aria2Secret = ""
				out = append(out, sd)
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"devices": out})
		case http.MethodPost:
			var req db.NasDeviceRow
			if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 2<<20)).Decode(&req); err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			if strings.TrimSpace(req.DeviceID) == "" {
				req.DeviceID = fmt.Sprintf("nas-%d", time.Now().UnixMilli())
			}
			if err := s.Store.UpsertNasDevice(ctx, req); err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			s.nas.invalidateDSM(req.DeviceID)
			s.nas.mu.Lock()
			delete(s.nas.qbSessions, req.DeviceID)
			s.nas.mu.Unlock()
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "device_id": req.DeviceID})
		case http.MethodDelete:
			id := strings.TrimSpace(r.URL.Query().Get("device_id"))
			if id == "" {
				http.Error(w, "device_id required", http.StatusBadRequest)
				return
			}
			if err := s.Store.DeleteNasDevice(ctx, id); err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			s.nas.invalidateDSM(id)
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
		default:
			w.WriteHeader(http.StatusMethodNotAllowed)
		}
	})

	// DSM System Utilization + Storage Pools + Route Status (Auto-Connects!)
	s.mux.HandleFunc("/v1/app/nas/overview", func(w http.ResponseWriter, r *http.Request) {
		ctx := r.Context()
		dev, err := s.resolveNasDevice(ctx, r.URL.Query().Get("device_id"))
		if err != nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"connected": false, "error": err.Error()})
			return
		}
		if strings.TrimSpace(dev.DsmLanURL) == "" && strings.TrimSpace(dev.DsmTailscaleURL) == "" && strings.TrimSpace(dev.DsmQuickConnectID) == "" {
			_ = json.NewEncoder(w).Encode(map[string]any{"connected": false, "device_id": dev.DeviceID, "name": dev.Name, "error": "该设备未配置群晖 DSM 地址"})
			return
		}

		sysRes, sess, err := s.nas.callDSM(ctx, *dev, "/webapi/entry.cgi", url.Values{
			"api": {"SYNO.Core.System"}, "version": {"1"}, "method": {"info"},
		})
		if err != nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"connected": false, "device_id": dev.DeviceID, "name": dev.Name, "error": err.Error()})
			return
		}

		utilRes, _, _ := s.nas.callDSM(ctx, *dev, "/webapi/entry.cgi", url.Values{
			"api": {"SYNO.Core.System.Utilization"}, "version": {"1"}, "method": {"get"},
		})
		storRes, _, _ := s.nas.callDSM(ctx, *dev, "/webapi/entry.cgi", url.Values{
			"api": {"SYNO.Storage.CGI.Storage"}, "version": {"1"}, "method": {"load_info"},
		})

		sysData, _ := sysRes["data"].(map[string]any)
		utilData, _ := utilRes["data"].(map[string]any)
		storData, _ := storRes["data"].(map[string]any)

		cpuPct := 0.0
		if cpu, ok := utilData["cpu"].(map[string]any); ok {
			cpuPct = mapFloat(cpu, "user_load") + mapFloat(cpu, "system_load")
		}
		memPct := 0.0
		if mem, ok := utilData["memory"].(map[string]any); ok {
			memPct = mapFloat(mem, "real_usage")
		}
		var netRx, netTx int64
		if nets, ok := utilData["network"].([]any); ok {
			for _, n := range nets {
				if nm, ok := n.(map[string]any); ok && firstContainerString(nm, "device") == "total" {
					netRx = mapInt64(nm, "rx")
					netTx = mapInt64(nm, "tx")
				}
			}
		}

		var volumes []map[string]any
		if vols, ok := storData["volumes"].([]any); ok {
			for _, v := range vols {
				vm, ok := v.(map[string]any)
				if !ok {
					continue
				}
				sz, _ := vm["size"].(map[string]any)
				volumes = append(volumes, map[string]any{
					"id":          firstContainerString(vm, "id", "volume_path"),
					"status":      firstContainerString(vm, "status"),
					"fs_type":     firstContainerString(vm, "fs_type"),
					"total_bytes": mapInt64(sz, "total"),
					"used_bytes":  mapInt64(sz, "used"),
				})
			}
		}
		var disks []map[string]any
		if ds, ok := storData["disks"].([]any); ok {
			for _, d := range ds {
				dm, ok := d.(map[string]any)
				if !ok {
					continue
				}
				disks = append(disks, map[string]any{
					"name":   firstContainerString(dm, "name", "id"),
					"model":  firstContainerString(dm, "model"),
					"temp":   mapInt64(dm, "temp"),
					"status": firstContainerString(dm, "smart_status", "status"),
				})
			}
		}

		_ = json.NewEncoder(w).Encode(map[string]any{
			"connected":   true,
			"device_id":   dev.DeviceID,
			"name":        dev.Name,
			"route_kind":  sess.RouteKind,
			"base_url":    sess.BaseURL,
			"model":       firstContainerString(sysData, "model"),
			"dsm_version": firstContainerString(sysData, "firmware_ver"),
			"sys_temp":    mapInt64(sysData, "sys_temp"),
			"uptime_sec":  mapInt64(sysData, "up_time"),
			"ram_mb":      mapInt64(sysData, "ram_size"),
			"cpu_pct":     cpuPct,
			"mem_pct":     memPct,
			"net_rx_bps":  netRx,
			"net_tx_bps":  netTx,
			"volumes":     volumes,
			"disks":       disks,
		})
	})

	// DSM Container Manager (Docker): List
	s.mux.HandleFunc("/v1/app/nas/docker/list", func(w http.ResponseWriter, r *http.Request) {
		ctx := r.Context()
		dev, err := s.resolveNasDevice(ctx, r.URL.Query().Get("device_id"))
		if err != nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"containers": []any{}, "error": err.Error()})
			return
		}
		res, _, err := s.nas.callDSM(ctx, *dev, "/webapi/entry.cgi", url.Values{
			"api": {"SYNO.Docker.Container"}, "version": {"1"}, "method": {"list"},
			"limit": {"-1"}, "offset": {"0"}, "type": {"all"},
		})
		if err != nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"containers": []any{}, "error": err.Error()})
			return
		}
		data, _ := res["data"].(map[string]any)
		rawList, _ := data["containers"].([]any)
		containers := make([]map[string]any, 0, len(rawList))
		for _, item := range rawList {
			cm, ok := item.(map[string]any)
			if !ok {
				continue
			}
			containers = append(containers, map[string]any{
				"name":       firstContainerString(cm, "name"),
				"image":      firstContainerString(cm, "image"),
				"status":     firstContainerString(cm, "status"),
				"running":    strings.EqualFold(firstContainerString(cm, "status"), "running"),
				"cpu_pct":    mapFloat(cm, "cpu"),
				"mem_bytes":  mapInt64(cm, "memory"),
				"mem_pct":    mapFloat(cm, "memoryPercent"),
				"up_time":    mapInt64(cm, "up_time"),
				"finished":   firstContainerString(cm, "finished"),
			})
		}
		sort.Slice(containers, func(i, j int) bool {
			ri, _ := containers[i]["running"].(bool)
			rj, _ := containers[j]["running"].(bool)
			if ri != rj {
				return ri
			}
			return fmt.Sprint(containers[i]["name"]) < fmt.Sprint(containers[j]["name"])
		})
		_ = json.NewEncoder(w).Encode(map[string]any{"containers": containers})
	})

	// DSM Container Manager: Start / Stop / Restart
	s.mux.HandleFunc("/v1/app/nas/docker/action", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		var req struct {
			DeviceID string `json:"device_id"`
			Name     string `json:"name"`
			Action   string `json:"action"` // start | stop | restart
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		dev, err := s.resolveNasDevice(r.Context(), req.DeviceID)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		method := strings.ToLower(strings.TrimSpace(req.Action))
		if method != "start" && method != "stop" && method != "restart" {
			http.Error(w, "invalid action", http.StatusBadRequest)
			return
		}
		_, _, err = s.nas.callDSM(r.Context(), *dev, "/webapi/entry.cgi", url.Values{
			"api": {"SYNO.Docker.Container"}, "version": {"1"}, "method": {method}, "name": {req.Name},
		})
		if err != nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error": err.Error()})
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
	})

	// DSM Container Manager: Live Container Logs (LanStash multi-API + field parser!)
	s.mux.HandleFunc("/v1/app/nas/docker/logs", func(w http.ResponseWriter, r *http.Request) {
		ctx := r.Context()
		dev, err := s.resolveNasDevice(ctx, r.URL.Query().Get("device_id"))
		if err != nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"lines": []any{}, "error": err.Error()})
			return
		}
		name := strings.TrimSpace(r.URL.Query().Get("name"))
		if name == "" {
			http.Error(w, "name required", http.StatusBadRequest)
			return
		}
		type logLine struct {
			Time    string `json:"time"`
			Level   string `json:"level"`
			Stream  string `json:"stream"`
			Message string `json:"message"`
		}
		var out []logLine

		// 1. Primary: SYNO.Docker.Container.Log get_date_list -> get (exact LanStash ContainerManager order)
		dateRes, _, _ := s.nas.callDSM(ctx, *dev, "/webapi/entry.cgi", url.Values{
			"api": {"SYNO.Docker.Container.Log"}, "version": {"1"}, "method": {"get_date_list"}, "name": {name},
		})
		dateStr := time.Now().Format("2006-01-02")
		if dData, ok := dateRes["data"].(map[string]any); ok {
			if dates, ok := dData["dates"].([]any); ok && len(dates) > 0 {
				if latest := strings.TrimSpace(fmt.Sprint(dates[len(dates)-1])); latest != "" {
					dateStr = latest
				}
			}
		}

		logRes, _, logErr := s.nas.callDSM(ctx, *dev, "/webapi/entry.cgi", url.Values{
			"api": {"SYNO.Docker.Container.Log"}, "version": {"1"}, "method": {"get"},
			"name": {name}, "date": {dateStr}, "limit": {"200"}, "offset": {"0"}, "sort_dir": {"DESC"},
		})
		if logErr == nil {
			if lData, ok := logRes["data"].(map[string]any); ok {
				rawLogs, _ := lData["logs"].([]any)
				for _, entry := range rawLogs {
					if em, ok := entry.(map[string]any); ok {
						out = append(out, logLine{
							Time:    firstContainerString(em, "created", "date", "time", "timestamp"),
							Level:   parseServiceEventLevel(em["stream"]),
							Stream:  firstContainerString(em, "stream", "type"),
							Message: activityText(em),
						})
					} else if sLine, ok := entry.(string); ok {
						out = append(out, logLine{Level: "info", Stream: "stdout", Message: sLine})
					}
				}
			}
		}

		// 2. Fallback: SYNO.Docker.Log (DSM Container Manager activity/events log)
		if len(out) == 0 {
			fbRes, _, _ := s.nas.callDSM(ctx, *dev, "/webapi/entry.cgi", url.Values{
				"api": {"SYNO.Docker.Log"}, "version": {"1"}, "method": {"list"},
				"limit": {"100"}, "offset": {"0"}, "sort_by": {"time"}, "sort_direction": {"DESC"},
			})
			if fData, ok := fbRes["data"].(map[string]any); ok {
				rawLogs, _ := fData["logs"].([]any)
				for _, entry := range rawLogs {
					em, ok := entry.(map[string]any)
					if !ok {
						continue
					}
					msg := activityText(em)
					if name != "" && !strings.Contains(strings.ToLower(msg), strings.ToLower(name)) &&
						!strings.EqualFold(firstContainerString(em, "container", "name", "target"), name) {
						continue
					}
					out = append(out, logLine{
						Time:    firstContainerString(em, "time", "created", "date"),
						Level:   parseServiceEventLevel(em["level"]),
						Stream:  firstContainerString(em, "user", "username", "account"),
						Message: msg,
					})
				}
			}
		}

		_ = json.NewEncoder(w).Encode(map[string]any{"date": dateStr, "lines": out})
	})

	// DSM File Station: List Shares or Subfolder (Full pagination — NO 100-item truncation!)
	s.mux.HandleFunc("/v1/app/nas/files/list", func(w http.ResponseWriter, r *http.Request) {
		ctx := r.Context()
		dev, err := s.resolveNasDevice(ctx, r.URL.Query().Get("device_id"))
		if err != nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"items": []any{}, "error": err.Error()})
			return
		}
		folderPath := strings.TrimSpace(r.URL.Query().Get("path"))
		var res map[string]any
		if folderPath == "" || folderPath == "/" {
			res, _, err = s.nas.callDSM(ctx, *dev, "/webapi/entry.cgi", url.Values{
				"api": {"SYNO.FileStation.List"}, "version": {"2"}, "method": {"list_share"},
				"additional": {`["real_path","size","time","perm"]`},
			})
		} else {
			res, _, err = s.nas.callDSM(ctx, *dev, "/webapi/entry.cgi", url.Values{
				"api": {"SYNO.FileStation.List"}, "version": {"2"}, "method": {"list"},
				"folder_path": {folderPath}, "limit": {"2000"}, "offset": {"0"},
				"sort_by": {"name"}, "sort_direction": {"asc"},
				"additional": {`["real_path","size","time","type"]`},
			})
		}
		if err != nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"items": []any{}, "error": err.Error()})
			return
		}
		data, _ := res["data"].(map[string]any)
		var rawItems []any
		if shares, ok := data["shares"].([]any); ok {
			rawItems = shares
		} else if files, ok := data["files"].([]any); ok {
			rawItems = files
		}
		items := make([]map[string]any, 0, len(rawItems))
		for _, it := range rawItems {
			im, ok := it.(map[string]any)
			if !ok {
				continue
			}
			add, _ := im["additional"].(map[string]any)
			tm, _ := add["time"].(map[string]any)
			isDir, _ := im["isdir"].(bool)
			p := firstContainerString(im, "path")
			items = append(items, map[string]any{
				"name":     firstContainerString(im, "name"),
				"path":     p,
				"is_dir":   isDir,
				"size":     mapInt64(add, "size"),
				"modified": mapInt64(tm, "mtime"),
				"ext":      strings.TrimPrefix(strings.ToLower(path.Ext(p)), "."),
			})
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"path": folderPath, "items": items})
	})

	// DSM File Station: Authenticated Range-Capable Video/File Stream Proxy!
	// Fixes user bug: "群晖文件管理无法播放视频 / 播放器没有获取文件" across ALL 4 platforms!
	s.mux.HandleFunc("/v1/app/nas/files/stream", func(w http.ResponseWriter, r *http.Request) {
		if !s.appQueryAuthorized(r) {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		ctx := r.Context()
		dev, err := s.resolveNasDevice(ctx, r.URL.Query().Get("device_id"))
		if err != nil {
			http.Error(w, err.Error(), http.StatusNotFound)
			return
		}
		filePath := strings.TrimSpace(r.URL.Query().Get("path"))
		if filePath == "" {
			http.Error(w, "path required", http.StatusBadRequest)
			return
		}
		sess, err := s.nas.ensureDSMSession(ctx, *dev, false)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		q := url.Values{}
		q.Set("api", "SYNO.FileStation.Download")
		q.Set("version", "2")
		q.Set("method", "download")
		q.Set("path", filePath)
		q.Set("mode", "open")
		q.Set("_sid", sess.SID)
		if sess.SynoToken != "" {
			q.Set("SynoToken", sess.SynoToken)
		}
		dlURL := sess.BaseURL + "/webapi/entry.cgi?" + q.Encode()
		streamClient := newNasHTTPClient(0, false) // NO timeout, NO redirect credential strip!
		upReq, err := http.NewRequestWithContext(ctx, r.Method, dlURL, nil)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		if rng := r.Header.Get("Range"); rng != "" {
			upReq.Header.Set("Range", rng)
		}
		if sess.SynoToken != "" {
			upReq.Header.Set("X-SYNO-TOKEN", sess.SynoToken)
		}
		upResp, err := streamClient.Do(upReq)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		defer upResp.Body.Close()

		for _, h := range []string{"Content-Type", "Content-Length", "Content-Range", "Accept-Ranges", "ETag", "Last-Modified"} {
			if v := upResp.Header.Get(h); v != "" {
				w.Header().Set(h, v)
			}
		}
		if w.Header().Get("Accept-Ranges") == "" {
			w.Header().Set("Accept-Ranges", "bytes")
		}
		w.WriteHeader(upResp.StatusCode)
		if r.Method != http.MethodHead {
			_, _ = io.Copy(w, upResp.Body)
		}
	})

	// Synology Photos: Date-Grouped Timeline + People Recognition + Authenticated Thumb Proxy!
	s.mux.HandleFunc("/v1/app/nas/photos/list", func(w http.ResponseWriter, r *http.Request) {
		ctx := r.Context()
		dev, err := s.resolveNasDevice(ctx, r.URL.Query().Get("device_id"))
		if err != nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"items": []any{}, "error": err.Error()})
			return
		}
		offset, _ := strconv.Atoi(r.URL.Query().Get("offset"))
		limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
		if limit <= 0 || limit > 250 {
			limit = 120
		}
		personID := strings.TrimSpace(r.URL.Query().Get("person_id"))
		params := url.Values{
			"api":        {"SYNO.Foto.Browse.Item"},
			"version":    {"4"},
			"method":     {"list"},
			"offset":     {strconv.Itoa(offset)},
			"limit":      {strconv.Itoa(limit)},
			"additional": {`["thumbnail","resolution","orientation","video_convert","video_meta"]`},
		}
		if personID != "" {
			params.Set("person_id", personID)
		}
		res, _, err := s.nas.callDSM(ctx, *dev, "/webapi/entry.cgi", params)
		if err != nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"items": []any{}, "error": err.Error()})
			return
		}
		data, _ := res["data"].(map[string]any)
		rawList, _ := data["list"].([]any)
		items := make([]map[string]any, 0, len(rawList))
		for _, it := range rawList {
			im, ok := it.(map[string]any)
			if !ok {
				continue
			}
			id := mapInt64(im, "id")
			tUnix := mapInt64(im, "time")
			t := time.Unix(tUnix, 0).Local()
			add, _ := im["additional"].(map[string]any)
			th, _ := add["thumbnail"].(map[string]any)
			cacheKey := firstContainerString(th, "cache_key")
			items = append(items, map[string]any{
				"id":        id,
				"filename":  firstContainerString(im, "filename"),
				"type":      firstContainerString(im, "type"),
				"time":      tUnix,
				"date_key":  t.Format("2006-01-02"),
				"month_key": t.Format("2006年01月"),
				"cache_key": cacheKey,
				"thumb_url": fmt.Sprintf("/v1/app/nas/photos/thumb?device_id=%s&id=%d&cache_key=%s&k=%s",
					url.QueryEscape(dev.DeviceID), id, url.QueryEscape(cacheKey), url.QueryEscape(s.appKey())),
			})
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"items":       items,
			"next_offset": offset + len(items),
			"has_more":    len(items) >= limit,
		})
	})

	s.mux.HandleFunc("/v1/app/nas/photos/people", func(w http.ResponseWriter, r *http.Request) {
		ctx := r.Context()
		dev, err := s.resolveNasDevice(ctx, r.URL.Query().Get("device_id"))
		if err != nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"people": []any{}, "error": err.Error()})
			return
		}
		res, _, err := s.nas.callDSM(ctx, *dev, "/webapi/entry.cgi", url.Values{
			"api": {"SYNO.Foto.Browse.Person"}, "version": {"2"}, "method": {"list"},
			"offset": {"0"}, "limit": {"80"}, "additional": {`["thumbnail"]`},
		})
		if err != nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"people": []any{}, "error": err.Error()})
			return
		}
		data, _ := res["data"].(map[string]any)
		rawList, _ := data["list"].([]any)
		people := make([]map[string]any, 0, len(rawList))
		for _, it := range rawList {
			pm, ok := it.(map[string]any)
			if !ok {
				continue
			}
			people = append(people, map[string]any{
				"id":         mapInt64(pm, "id"),
				"name":       firstContainerString(pm, "name"),
				"item_count": mapInt64(pm, "item_count"),
			})
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"people": people})
	})

	s.mux.HandleFunc("/v1/app/nas/photos/thumb", func(w http.ResponseWriter, r *http.Request) {
		if !s.appQueryAuthorized(r) {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		ctx := r.Context()
		dev, err := s.resolveNasDevice(ctx, r.URL.Query().Get("device_id"))
		if err != nil {
			http.Error(w, err.Error(), http.StatusNotFound)
			return
		}
		sess, err := s.nas.ensureDSMSession(ctx, *dev, false)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		q := url.Values{
			"api":       {"SYNO.Foto.Thumbnail"},
			"version":   {"2"},
			"method":    {"get"},
			"type":      {"unit"},
			"size":      {"sm"},
			"id":        {r.URL.Query().Get("id")},
			"cache_key": {r.URL.Query().Get("cache_key")},
			"_sid":      {sess.SID},
		}
		if sess.SynoToken != "" {
			q.Set("SynoToken", sess.SynoToken)
		}
		req, _ := http.NewRequestWithContext(ctx, http.MethodGet, sess.BaseURL+"/webapi/entry.cgi?"+q.Encode(), nil)
		resp, err := sess.Client.Do(req)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		defer resp.Body.Close()
		w.Header().Set("Content-Type", resp.Header.Get("Content-Type"))
		w.Header().Set("Cache-Control", "public, max-age=86400")
		w.WriteHeader(resp.StatusCode)
		_, _ = io.Copy(w, resp.Body)
	})

	// qBittorrent (Supports Passwordless LAN Bypass & Authenticated WebUI!)
	s.mux.HandleFunc("/v1/app/nas/qb/list", func(w http.ResponseWriter, r *http.Request) {
		ctx := r.Context()
		dev, err := s.resolveNasDevice(ctx, r.URL.Query().Get("device_id"))
		if err != nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"torrents": []any{}, "error": err.Error()})
			return
		}
		sess, err := s.nas.ensureQBSession(ctx, *dev)
		if err != nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"torrents": []any{}, "error": err.Error()})
			return
		}
		req, _ := http.NewRequestWithContext(ctx, http.MethodGet, sess.BaseURL+"/api/v2/torrents/info?sort=added_on&reverse=true", nil)
		resp, err := sess.Client.Do(req)
		if err != nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"torrents": []any{}, "error": err.Error()})
			return
		}
		defer resp.Body.Close()
		var torrents []map[string]any
		_ = json.NewDecoder(resp.Body).Decode(&torrents)
		if torrents == nil {
			torrents = []map[string]any{}
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"base_url": sess.BaseURL, "torrents": torrents})
	})

	s.mux.HandleFunc("/v1/app/nas/qb/action", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		var req struct {
			DeviceID string `json:"device_id"`
			Action   string `json:"action"` // pause | resume | delete | add
			Hashes   string `json:"hashes"`
			URLs     string `json:"urls"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		dev, err := s.resolveNasDevice(r.Context(), req.DeviceID)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		sess, err := s.nas.ensureQBSession(r.Context(), *dev)
		if err != nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error": err.Error()})
			return
		}
		form := url.Values{}
		var endpoint string
		switch req.Action {
		case "pause":
			endpoint = "/api/v2/torrents/pause"
			form.Set("hashes", req.Hashes)
		case "resume":
			endpoint = "/api/v2/torrents/resume"
			form.Set("hashes", req.Hashes)
		case "delete":
			endpoint = "/api/v2/torrents/delete"
			form.Set("hashes", req.Hashes)
			form.Set("deleteFiles", "false")
		case "add":
			endpoint = "/api/v2/torrents/add"
			form.Set("urls", req.URLs)
		default:
			http.Error(w, "invalid qb action", http.StatusBadRequest)
			return
		}
		upReq, _ := http.NewRequestWithContext(r.Context(), http.MethodPost, sess.BaseURL+endpoint, strings.NewReader(form.Encode()))
		upReq.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		upReq.Header.Set("Referer", sess.BaseURL)
		upResp, err := sess.Client.Do(upReq)
		if err != nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error": err.Error()})
			return
		}
		upResp.Body.Close()
		// qBittorrent 5.x renamed pause/resume to stop/start; automatically fallback on 404!
		if upResp.StatusCode == http.StatusNotFound && (req.Action == "pause" || req.Action == "resume") {
			fbEndpoint := "/api/v2/torrents/stop"
			if req.Action == "resume" {
				fbEndpoint = "/api/v2/torrents/start"
			}
			fbReq, _ := http.NewRequestWithContext(r.Context(), http.MethodPost, sess.BaseURL+fbEndpoint, strings.NewReader(form.Encode()))
			fbReq.Header.Set("Content-Type", "application/x-www-form-urlencoded")
			fbReq.Header.Set("Referer", sess.BaseURL)
			if fbResp, ferr := sess.Client.Do(fbReq); ferr == nil {
				fbResp.Body.Close()
			}
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
	})

	// Aria2 JSON-RPC
	s.mux.HandleFunc("/v1/app/nas/aria2/list", func(w http.ResponseWriter, r *http.Request) {
		ctx := r.Context()
		dev, err := s.resolveNasDevice(ctx, r.URL.Query().Get("device_id"))
		if err != nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"tasks": []any{}, "error": err.Error()})
			return
		}
		rpcURL := normalizeNasURL(dev.Aria2URL, false)
		if rpcURL == "" {
			_ = json.NewEncoder(w).Encode(map[string]any{"tasks": []any{}, "error": "未配置 Aria2 RPC 地址"})
			return
		}
		client := newNasHTTPClient(8*time.Second, true)
		callRPC := func(method string, extra ...any) []map[string]any {
			params := []any{}
			if strings.TrimSpace(dev.Aria2Secret) != "" {
				params = append(params, "token:"+strings.TrimSpace(dev.Aria2Secret))
			}
			params = append(params, extra...)
			body, _ := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": "glass", "method": method, "params": params})
			req, _ := http.NewRequestWithContext(ctx, http.MethodPost, rpcURL, bytes.NewReader(body))
			req.Header.Set("Content-Type", "application/json")
			resp, err := client.Do(req)
			if err != nil {
				return nil
			}
			defer resp.Body.Close()
			var out struct {
				Result []map[string]any `json:"result"`
			}
			_ = json.NewDecoder(resp.Body).Decode(&out)
			return out.Result
		}
		var tasks []map[string]any
		tasks = append(tasks, callRPC("aria2.tellActive")...)
		tasks = append(tasks, callRPC("aria2.tellWaiting", 0, 50)...)
		tasks = append(tasks, callRPC("aria2.tellStopped", 0, 50)...)
		if tasks == nil {
			tasks = []map[string]any{}
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"tasks": tasks})
	})

	s.mux.HandleFunc("/v1/app/nas/aria2/action", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		var req struct {
			DeviceID string `json:"device_id"`
			Action   string `json:"action"` // add | pause | unpause | remove
			GID      string `json:"gid"`
			URI      string `json:"uri"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		dev, err := s.resolveNasDevice(r.Context(), req.DeviceID)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		rpcURL := normalizeNasURL(dev.Aria2URL, false)
		if rpcURL == "" {
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error": "未配置 Aria2 RPC 地址"})
			return
		}
		params := []any{}
		if strings.TrimSpace(dev.Aria2Secret) != "" {
			params = append(params, "token:"+strings.TrimSpace(dev.Aria2Secret))
		}
		var method string
		switch req.Action {
		case "add":
			method = "aria2.addUri"
			params = append(params, []string{strings.TrimSpace(req.URI)})
		case "pause":
			method = "aria2.pause"
			params = append(params, req.GID)
		case "unpause":
			method = "aria2.unpause"
			params = append(params, req.GID)
		case "remove":
			method = "aria2.remove"
			params = append(params, req.GID)
		default:
			http.Error(w, "invalid aria2 action", http.StatusBadRequest)
			return
		}
		body, _ := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": "glass", "method": method, "params": params})
		client := newNasHTTPClient(10*time.Second, true)
		upReq, _ := http.NewRequestWithContext(r.Context(), http.MethodPost, rpcURL, bytes.NewReader(body))
		upReq.Header.Set("Content-Type", "application/json")
		resp, err := client.Do(upReq)
		if err != nil {
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error": err.Error()})
			return
		}
		resp.Body.Close()
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
	})
}
