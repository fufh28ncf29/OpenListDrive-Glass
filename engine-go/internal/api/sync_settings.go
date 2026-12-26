package api

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/syncmeta"
)

type syncSettings struct {
	mu sync.Mutex
	cfg syncmeta.SyncConfig
	active syncmeta.CloudSyncRequest
	closed bool
}

type storedToggles struct {
	IntervalSeconds int `json:"interval_seconds,omitempty"`
	syncmeta.ScopeToggles
	SiteID string `json:"site_id,omitempty"`
}

func (s *Server) loadSyncSettings() {
	s.settings.cfg = syncmeta.DefaultConfig("local-device")
	on, device, root, scopes, err := s.Store.ReadSyncSettings(context.Background())
	if err != nil || scopes == "" { return }
	var saved storedToggles
	if err := json.Unmarshal([]byte(scopes), &saved); err != nil { return }
	s.settings.cfg = syncmeta.SyncConfig{
		IntervalSeconds:saved.IntervalSeconds, Enabled:on && saved.SiteID != "", SiteID:saved.SiteID,
		DeviceID:device, CloudRoot:root, Scopes:saved.ScopeToggles,
	}
}

func (s *Server) SetDeviceID(id string) {
	s.settings.mu.Lock()
	defer s.settings.mu.Unlock()
	if id != "" { s.settings.cfg.DeviceID = id }
}

func (s *Server) syncConfig() syncmeta.SyncConfig {
	s.settings.mu.Lock()
	defer s.settings.mu.Unlock()
	return s.settings.cfg
}

// Never fall back to the most recently connected site for a cloud write.
func (s *Server) syncTarget(site string) (syncmeta.CloudSyncRequest, bool) {
	s.app.mu.RLock()
	current := s.app.host.ActiveSiteID
	s.app.mu.RUnlock()
	if current == "" || (site != "" && site != current) {
		return syncmeta.CloudSyncRequest{}, false
	}
	s.cinemaMu.RLock()
	sess, ok := s.cinemaSessions[current]
	s.cinemaMu.RUnlock()
	return syncmeta.CloudSyncRequest{SiteID:current, OpenListBaseURL:sess.OpenListURL, OpenListToken:sess.OpenListToken}, ok && sess.OpenListURL != ""
}

func (s *Server) configureSync(ctx context.Context, cfg syncmeta.SyncConfig) error {
	s.settings.mu.Lock()
	defer s.settings.mu.Unlock()
	if s.settings.closed { return fmt.Errorf("engine closed") }
	if cfg.Enabled {
		target, ok := s.syncTarget(cfg.SiteID)
		if !ok { return fmt.Errorf("请先连接要同步的站点") }
		cfg.SiteID = target.SiteID
	}
	if strings.TrimSpace(cfg.DeviceID) == "" { cfg.DeviceID = s.settings.cfg.DeviceID }
	if strings.TrimSpace(cfg.CloudRoot) == "" { cfg.CloudRoot = "/.glass" }
	if cfg.IntervalSeconds < 15 || cfg.IntervalSeconds > 86400 { cfg.IntervalSeconds = 120 }
	raw, err := json.Marshal(storedToggles{IntervalSeconds:cfg.IntervalSeconds, ScopeToggles:cfg.Scopes, SiteID:cfg.SiteID})
	if err != nil { return err }
	if err := s.Store.SaveSyncSettings(ctx, cfg.Enabled, cfg.DeviceID, cfg.CloudRoot, string(raw)); err != nil { return err }
	s.settings.cfg = cfg
	s.reconcileSyncLocked()
	return nil
}

func (s *Server) reconcileSync() {
	s.settings.mu.Lock()
	defer s.settings.mu.Unlock()
	s.reconcileSyncLocked()
}

func (s *Server) reconcileSyncLocked() {
	cfg := s.settings.cfg
	req, ok := s.syncTarget(cfg.SiteID)
	if s.settings.closed || !cfg.Enabled || !ok || cfg.SiteID == "" {
		if s.settings.active.SiteID != "" {
			s.SyncRunner.StopPeriodic()
			s.settings.active = syncmeta.CloudSyncRequest{}
		}
		return
	}
	req.Config = cfg
	if req == s.settings.active { return }
	s.SyncRunner.StartPeriodic(s.Store, req, time.Duration(cfg.IntervalSeconds)*time.Second)
	s.settings.active = req
}
