package api

import (
	"crypto/sha256"
	"crypto/subtle"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/lyrics"
	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/renamer"
)

//go:embed music_ui.html
var musicPage []byte

var (
	musicAudioExts   = []string{"mp3", "flac", "wav", "aac", "m4a", "ogg", "opus", "wma", "aiff", "aif", "alac"}
	musicAudioExtSet = map[string]bool{
		"mp3": true, "flac": true, "wav": true, "aac": true, "m4a": true,
		"ogg": true, "opus": true, "wma": true, "aiff": true, "aif": true, "alac": true,
	}
	musicLyricExtSet = map[string]bool{"lrc": true, "ttml": true, "yrc": true}
	musicCoverExtSet = map[string]bool{"jpg": true, "jpeg": true, "png": true, "webp": true}
	neteasePlIDRx    = regexp.MustCompile(`(?:playlist\?id=|playlist/|^)(\d{5,15})`)

	musicCoverSem      = make(chan struct{}, 8)
	musicCoverInflight = map[string]chan struct{}{}
	musicCoverMu       sync.Mutex
)

func (s *Server) musicKey() string {
	hash := sha256.Sum256([]byte("glass-music:" + s.Token))
	return hex.EncodeToString(hash[:])
}

func (s *Server) authorizedMusic(reqPath, token string) bool {
	if strings.HasPrefix(reqPath, "/v1/music/") ||
		reqPath == "/v1/favorites" ||
		reqPath == "/v1/playlists" ||
		reqPath == "/v1/scopes" {
		return subtle.ConstantTimeCompare([]byte(token), []byte(s.musicKey())) == 1
	}
	return false
}

func (s *Server) musicAssetAuthorized(r *http.Request) bool {
	if s.Token == "" {
		return true
	}
	k := strings.TrimSpace(r.URL.Query().Get("k"))
	if k != "" && subtle.ConstantTimeCompare([]byte(k), []byte(s.musicKey())) == 1 {
		return true
	}
	got := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
	if got == s.Token || subtle.ConstantTimeCompare([]byte(got), []byte(s.musicKey())) == 1 {
		return true
	}
	return false
}

func isMusicScopeKind(kind string) bool {
	k := strings.ToLower(strings.TrimSpace(kind))
	return k == "music" || k == "audio"
}

// MeloXConfig persists MeloX-Android v0.8.1 audio & lyrics preferences identically across all 4 platforms.
type MeloXConfig struct {
	AutoMixEnabled      bool      `json:"automix_enabled"`
	AutoMixCrossfadeSec float64   `json:"automix_crossfade_sec"`
	AutoMixIntroGuard   bool      `json:"automix_intro_guard"`
	AutoMixBeatSync     bool      `json:"automix_beat_sync"`
	ReplayGainEnabled   bool      `json:"replaygain_enabled"`
	ReplayGainTargetLUF float64   `json:"replaygain_target_lufs"`
	ReplayGainPreampDB  float64   `json:"replaygain_preamp_db"`
	EQEnabled           bool      `json:"eq_enabled"`
	EQPreset            string    `json:"eq_preset"`
	EQBands             []float64 `json:"eq_bands"` // 10-band: 31,62,125,250,500,1k,2k,4k,8k,16k
	LyricsAutoFetch     bool      `json:"lyrics_auto_fetch"`
	LyricsPreferYRC     bool      `json:"lyrics_prefer_yrc"`
	LyricsShowTrans     bool      `json:"lyrics_show_translation"`
	LyricsBlurInactive  bool      `json:"lyrics_blur_inactive"`
}

func defaultMeloXConfig() MeloXConfig {
	return MeloXConfig{
		AutoMixEnabled:      true,
		AutoMixCrossfadeSec: 6.0,
		AutoMixIntroGuard:   true,
		AutoMixBeatSync:     true,
		ReplayGainEnabled:   true,
		ReplayGainTargetLUF: -14.0,
		ReplayGainPreampDB:  0.0,
		EQEnabled:           false,
		EQPreset:            "flat",
		EQBands:             []float64{0, 0, 0, 0, 0, 0, 0, 0, 0, 0},
		LyricsAutoFetch:     true,
		LyricsPreferYRC:     true,
		LyricsShowTrans:     true,
		LyricsBlurInactive:  true,
	}
}

func (s *Server) loadMeloXConfig() MeloXConfig {
	cfg := defaultMeloXConfig()
	p := filepath.Join(s.Store.DataDir(), "melox-config.json")
	raw, err := os.ReadFile(p)
	if err == nil && len(raw) > 2 {
		_ = json.Unmarshal(raw, &cfg)
	}
	if len(cfg.EQBands) != 10 {
		cfg.EQBands = []float64{0, 0, 0, 0, 0, 0, 0, 0, 0, 0}
	}
	return cfg
}

func (s *Server) saveMeloXConfig(cfg MeloXConfig) error {
	if len(cfg.EQBands) != 10 {
		cfg.EQBands = []float64{0, 0, 0, 0, 0, 0, 0, 0, 0, 0}
	}
	p := filepath.Join(s.Store.DataDir(), "melox-config.json")
	_ = os.MkdirAll(filepath.Dir(p), 0o755)
	b, _ := json.MarshalIndent(cfg, "", "  ")
	return os.WriteFile(p, b, 0o644)
}

type MusicTrackItem struct {
	ID          string  `json:"id"`
	SiteID      string  `json:"site_id"`
	RemotePath  string  `json:"remote_path"`
	DirPath     string  `json:"dir_path"`
	Name        string  `json:"name"`
	Title       string  `json:"title"`
	Artist      string  `json:"artist"`
	Album       string  `json:"album"`
	TrackNum    int     `json:"track_num,omitempty"`
	DurationSec float64 `json:"duration_sec,omitempty"`
	Size        int64   `json:"size"`
	Modified    int64   `json:"modified"`
	Sign        string  `json:"sign,omitempty"`
	Ext         string  `json:"ext"`
	FormatBadge string  `json:"format_badge"`
	IsLossless  bool    `json:"is_lossless"`
	IsFavorite  bool    `json:"is_favorite"`
	LastPlayed  float64 `json:"last_played,omitempty"`
}

type MusicAlbumGroup struct {
	Key        string   `json:"key"`
	Name       string   `json:"name"`
	Artist     string   `json:"artist"`
	CoverPath  string   `json:"cover_path"`
	TrackCount int      `json:"track_count"`
	IsLossless bool     `json:"is_lossless"`
	TrackPaths []string `json:"track_paths"`
}

type MusicArtistGroup struct {
	Name       string   `json:"name"`
	CoverPath  string   `json:"cover_path"`
	TrackCount int      `json:"track_count"`
	AlbumCount int      `json:"album_count"`
	TrackPaths []string `json:"track_paths"`
}

type MusicFolderGroup struct {
	Path       string   `json:"path"`
	Name       string   `json:"name"`
	CoverPath  string   `json:"cover_path"`
	TrackCount int      `json:"track_count"`
	TrackPaths []string `json:"track_paths"`
}

type MusicPlaylistView struct {
	PlaylistID string   `json:"playlist_id"`
	SiteID     string   `json:"site_id"`
	Name       string   `json:"name"`
	TrackPaths []string `json:"track_paths"`
	CoverPath  string   `json:"cover_path,omitempty"`
	TrackCount int      `json:"track_count"`
	UpdatedAt  float64  `json:"updated_at"`
}

func (s *Server) registerMusicHub() {
	// 1. Unified Apple Music × MeloX-Android v0.8.1 Liquid Glass SPA
	s.mux.HandleFunc("/v1/music-ui", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Header().Set("Referrer-Policy", "no-referrer")
		w.Header().Set("Cache-Control", "no-store")
		_, _ = w.Write(musicPage)
	})

	// 2. Native Client Bootstrap (absorbs OpenList session, existing music scopes & indexed audio files)
	s.mux.HandleFunc("/v1/music/bootstrap", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		var req struct {
			SiteID        string            `json:"site_id"`
			OpenListURL   string            `json:"openlist_url"`
			OpenListToken string            `json:"openlist_token"`
			Scopes        []db.LibraryScope `json:"scopes,omitempty"`
			Files         []db.IndexedFile  `json:"files,omitempty"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 48<<20)).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		if strings.TrimSpace(req.SiteID) == "" {
			req.SiteID = "local-openlist"
		}
		if strings.TrimSpace(req.OpenListURL) != "" {
			s.setOpenListSession(req.SiteID, req.OpenListURL, req.OpenListToken)
		}

		ctx := r.Context()
		existingScopes, _ := s.Store.ListScopes(ctx, req.SiteID, "")
		existingByRoot := map[string]bool{}
		for _, es := range existingScopes {
			if isMusicScopeKind(es.Kind) {
				existingByRoot[strings.ToLower(db.NormalizePath(es.RootPath))] = true
			}
		}

		scopesSaved := 0
		for _, sc := range req.Scopes {
			normRoot := db.NormalizePath(sc.RootPath)
			if normRoot == "" || existingByRoot[strings.ToLower(normRoot)] {
				continue
			}
			sc.SiteID = req.SiteID
			sc.RootPath = normRoot
			sc.Kind = "music"
			if strings.TrimSpace(sc.ScopeID) == "" {
				sum := sha256.Sum256([]byte("music|" + req.SiteID + "|" + strings.ToLower(normRoot)))
				sc.ScopeID = "music_" + hex.EncodeToString(sum[:8])
			}
			if strings.TrimSpace(sc.Label) == "" {
				base := path.Base(normRoot)
				if base == "/" || base == "." || base == "" {
					base = "云端曲库"
				}
				sc.Label = base
			}
			if err := s.Store.UpsertScope(ctx, sc); err == nil {
				scopesSaved++
				existingByRoot[strings.ToLower(normRoot)] = true
			}
		}

		filesSaved := 0
		if len(req.Files) > 0 {
			for i := range req.Files {
				req.Files[i].SiteID = req.SiteID
				req.Files[i].RemotePath = db.NormalizePath(req.Files[i].RemotePath)
				if strings.TrimSpace(req.Files[i].DirPath) == "" {
					req.Files[i].DirPath = db.NormalizePath(path.Dir(req.Files[i].RemotePath))
				}
			}
			if err := s.Store.UpsertIndexedFiles(ctx, req.Files); err == nil {
				filesSaved = len(req.Files)
			}
		}

		s.logDiag("INFO", "Music", fmt.Sprintf("Bootstrap site=%s scopes_added=%d files_imported=%d", req.SiteID, scopesSaved, filesSaved))
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":             true,
			"site_id":        req.SiteID,
			"scopes_added":   scopesSaved,
			"files_imported": filesSaved,
		})
	})

	// 3. Built-in Live OpenList Cloud Directory Picker for Music (`/v1/music/openlist/ls`)
	s.mux.HandleFunc("/v1/music/openlist/ls", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		var req struct {
			SiteID        string `json:"site_id"`
			DirPath       string `json:"dir_path"`
			OpenListURL   string `json:"openlist_url"`
			OpenListToken string `json:"openlist_token"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64*1024)).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		olURL, olTok := s.resolveOpenListSession(req.SiteID, req.OpenListURL, req.OpenListToken)
		olURL = strings.TrimRight(strings.TrimSpace(olURL), "/")
		if olURL == "" {
			http.Error(w, "OpenList 会话尚未连接，请先在首页连接站点", http.StatusServiceUnavailable)
			return
		}
		dir := db.NormalizePath(req.DirPath)
		olClient := renamer.NewOpenListClient(olURL, olTok)
		olClient.HTTP = photosDirectHTTP
		entries, err := olClient.ListDir(r.Context(), dir)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		type dirRow struct {
			Name     string `json:"name"`
			Path     string `json:"path"`
			IsDir    bool   `json:"is_dir"`
			Size     int64  `json:"size"`
			Modified string `json:"modified,omitempty"`
		}
		dirs := make([]dirRow, 0)
		audioCount := 0
		for _, e := range entries {
			if e.IsDir {
				if strings.HasPrefix(e.Name, ".") || strings.HasPrefix(e.Name, "@") {
					continue
				}
				dirs = append(dirs, dirRow{
					Name:     e.Name,
					Path:     db.NormalizePath(path.Join(dir, e.Name)),
					IsDir:    true,
					Size:     e.Size,
					Modified: e.Modified,
				})
			} else if musicAudioExtSet[fileExtLower(e.Name)] {
				audioCount++
			}
		}
		sort.Slice(dirs, func(i, j int) bool { return strings.ToLower(dirs[i].Name) < strings.ToLower(dirs[j].Name) })
		_ = json.NewEncoder(w).Encode(map[string]any{
			"dir_path":    dir,
			"dirs":        dirs,
			"audio_count": audioCount,
		})
	})

	// 4. Add / Refresh / Delete Explicit Music Scope (NEVER scans entire cloud drive!)
	s.mux.HandleFunc("/v1/music/sync-scope", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		var req struct {
			SiteID        string `json:"site_id"`
			ScopeID       string `json:"scope_id,omitempty"`
			RootPath      string `json:"root_path"`
			Label         string `json:"label,omitempty"`
			Delete        bool   `json:"delete,omitempty"`
			OpenListURL   string `json:"openlist_url,omitempty"`
			OpenListToken string `json:"openlist_token,omitempty"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 128*1024)).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		if strings.TrimSpace(req.SiteID) == "" {
			req.SiteID = "local-openlist"
		}
		ctx := r.Context()

		if req.Delete && strings.TrimSpace(req.ScopeID) != "" {
			if err := s.localLibrary().DeleteScope(ctx, req.ScopeID); err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			s.logDiag("INFO", "Music", fmt.Sprintf("Deleted music scope=%s", req.ScopeID))
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "deleted": req.ScopeID})
			return
		}

		normRoot := db.NormalizePath(req.RootPath)
		scopeID := strings.TrimSpace(req.ScopeID)
		if scopeID == "" {
			sum := sha256.Sum256([]byte("music|" + req.SiteID + "|" + strings.ToLower(normRoot)))
			scopeID = "music_" + hex.EncodeToString(sum[:8])
		}
		label := strings.TrimSpace(req.Label)
		if label == "" {
			base := path.Base(normRoot)
			if base == "/" || base == "." || base == "" {
				base = "云端曲库"
			}
			label = base
		}
		if err := s.localLibrary().UpsertScope(ctx, db.LibraryScope{
			ScopeID:  scopeID,
			SiteID:   req.SiteID,
			RootPath: normRoot,
			Kind:     "music",
			Label:    label,
		}); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}

		olURL, olTok := s.resolveOpenListSession(req.SiteID, req.OpenListURL, req.OpenListToken)
		olURL = strings.TrimRight(strings.TrimSpace(olURL), "/")
		scannedDirs := 0
		discoveredAudio := 0
		if olURL != "" {
			olClient := renamer.NewOpenListClient(olURL, olTok)
			olClient.HTTP = photosDirectHTTP
			queue := []string{normRoot}
			visited := map[string]bool{strings.ToLower(normRoot): true}
			var batch []db.IndexedFile
			const maxDirsPerSync = 240

			for len(queue) > 0 && scannedDirs < maxDirsPerSync {
				dir := queue[0]
				queue = queue[1:]
				scannedDirs++
				entries, err := olClient.ListDir(ctx, dir)
				if err != nil {
					s.logDiag("WARN", "Music", fmt.Sprintf("Sync list failed dir=%s err=%v", dir, err))
					continue
				}
				for _, e := range entries {
					childPath := db.NormalizePath(path.Join(dir, e.Name))
					if e.IsDir {
						if !strings.HasPrefix(e.Name, ".") && !strings.HasPrefix(e.Name, "@") {
							low := strings.ToLower(childPath)
							if !visited[low] {
								visited[low] = true
								queue = append(queue, childPath)
							}
						}
						continue
					}
					ext := fileExtLower(e.Name)
					if !musicAudioExtSet[ext] && !musicLyricExtSet[ext] && !musicCoverExtSet[ext] {
						continue
					}
					if musicAudioExtSet[ext] {
						discoveredAudio++
					}
					modSec := float64(0)
					if t, err := time.Parse(time.RFC3339, e.Modified); err == nil {
						modSec = float64(t.Unix())
					} else if t, err := time.Parse("2006-01-02T15:04:05Z", e.Modified); err == nil {
						modSec = float64(t.Unix())
					}
					batch = append(batch, db.IndexedFile{
						SiteID:     req.SiteID,
						DirPath:    dir,
						RemotePath: childPath,
						Name:       e.Name,
						IsDir:      false,
						Size:       e.Size,
						Modified:   modSec,
						Sign:       e.Sign,
						Thumb:      e.Thumb,
						FileType:   e.Type,
					})
					if len(batch) >= 300 {
						_ = s.Store.UpsertIndexedFiles(ctx, batch)
						batch = batch[:0]
					}
				}
			}
			if len(batch) > 0 {
				_ = s.Store.UpsertIndexedFiles(ctx, batch)
			}
		}

		s.logDiag("INFO", "Music", fmt.Sprintf("Synced scope=%s root=%s dirs=%d tracks=%d", scopeID, normRoot, scannedDirs, discoveredAudio))
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":           true,
			"scope_id":     scopeID,
			"root_path":    normRoot,
			"scanned_dirs": scannedDirs,
			"discovered":   discoveredAudio,
		})
	})

	// 5. Unified Music Feed (Tracks + Albums + Artists + Folders + Playlists + Recently Played + MeloX Config)
	s.mux.HandleFunc("/v1/music/feed", func(w http.ResponseWriter, r *http.Request) {
		ctx := r.Context()
		q := r.URL.Query()
		siteID := strings.TrimSpace(q.Get("site_id"))
		if siteID == "" {
			siteID = "local-openlist"
		}
		searchQ := strings.ToLower(strings.TrimSpace(q.Get("q")))

		allScopes, _ := s.Store.ListScopes(ctx, siteID, "")
		musicScopes := make([]db.LibraryScope, 0)
		for _, sc := range allScopes {
			if isMusicScopeKind(sc.Kind) {
				musicScopes = append(musicScopes, sc)
			}
		}

		tagMap, _ := s.Store.ListAssetTags(ctx, siteID, "music")
		favRows, _ := s.Store.ListFavorites(ctx, siteID, "music")
		favSet := make(map[string]bool, len(favRows))
		for _, fr := range favRows {
			if !fr.Deleted {
				favSet[db.NormalizePath(fr.RemotePath)] = true
			}
		}
		// Also honor legacy Android "audio" favorite kind seamlessly!
		audioFavRows, _ := s.Store.ListFavorites(ctx, siteID, "audio")
		for _, fr := range audioFavRows {
			if !fr.Deleted {
				favSet[db.NormalizePath(fr.RemotePath)] = true
			}
		}

		recentRows, _ := s.Store.ListRecentProgress(ctx, siteID, "music", 80)
		recentAtByPath := make(map[string]float64, len(recentRows))
		for _, pr := range recentRows {
			recentAtByPath[db.NormalizePath(pr.RemotePath)] = pr.UpdatedAt
		}

		seenPath := map[string]bool{}
		var rawFiles []db.IndexedFile
		for _, sc := range musicScopes {
			cursor := ""
			for {
				page, err := s.Store.QueryIndexedPaged(ctx, siteID, sc.RootPath, musicAudioExts, cursor, 500)
				if err != nil {
					break
				}
				for _, f := range page.Items {
					if f.IsDir {
						continue
					}
					norm := db.NormalizePath(f.RemotePath)
					if !seenPath[norm] {
						seenPath[norm] = true
						rawFiles = append(rawFiles, f)
					}
				}
				if !page.HasMore || page.NextCursor == "" {
					break
				}
				cursor = page.NextCursor
			}
		}

		tracks := make([]MusicTrackItem, 0, len(rawFiles))
		albumMap := map[string]*MusicAlbumGroup{}
		artistMap := map[string]*MusicArtistGroup{}
		artistAlbums := map[string]map[string]bool{}
		folderMap := map[string]*MusicFolderGroup{}
		losslessCount := 0

		for _, f := range rawFiles {
			norm := db.NormalizePath(f.RemotePath)
			dirNorm := db.NormalizePath(f.DirPath)
			ext := fileExtLower(f.Name)
			badge, lossless := audioFormatBadge(ext)
			if lossless {
				losslessCount++
			}

			guessArtist, guessTitle := guessTrackArtistTitle(f.Name)
			folderName := path.Base(dirNorm)
			if folderName == "/" || folderName == "." || folderName == "" {
				folderName = "未分类专辑"
			}

			title := guessTitle
			artist := guessArtist
			album := folderName
			trackNum := 0
			var durSec float64
			if tag, ok := tagMap[norm]; ok {
				if strings.TrimSpace(tag.Title) != "" {
					title = strings.TrimSpace(tag.Title)
				}
				if strings.TrimSpace(tag.Artist) != "" {
					artist = strings.TrimSpace(tag.Artist)
				}
				if strings.TrimSpace(tag.Album) != "" {
					album = strings.TrimSpace(tag.Album)
				}
				if tag.TrackNum != nil {
					trackNum = *tag.TrackNum
				}
				if tag.DurationSec != nil {
					durSec = *tag.DurationSec
				}
			}
			if title == "" {
				title = strings.TrimSuffix(f.Name, path.Ext(f.Name))
			}
			if artist == "" {
				artist = "未知歌手"
			}
			if album == "" {
				album = folderName
			}

			item := MusicTrackItem{
				ID:          siteID + "::" + norm,
				SiteID:      siteID,
				RemotePath:  norm,
				DirPath:     dirNorm,
				Name:        f.Name,
				Title:       title,
				Artist:      artist,
				Album:       album,
				TrackNum:    trackNum,
				DurationSec: durSec,
				Size:        f.Size,
				Modified:    int64(f.Modified),
				Sign:        f.Sign,
				Ext:         ext,
				FormatBadge: badge,
				IsLossless:  lossless,
				IsFavorite:  favSet[norm],
				LastPlayed:  recentAtByPath[norm],
			}

			if searchQ != "" {
				hay := strings.ToLower(item.Title + " " + item.Artist + " " + item.Album + " " + item.Name + " " + item.DirPath)
				if !strings.Contains(hay, searchQ) {
					continue
				}
			}
			tracks = append(tracks, item)

			// Album aggregation
			albKey := strings.ToLower(album + "|" + dirNorm)
			ag, ok := albumMap[albKey]
			if !ok {
				ag = &MusicAlbumGroup{Key: albKey, Name: album, Artist: artist, CoverPath: norm, TrackPaths: make([]string, 0)}
				albumMap[albKey] = ag
			}
			ag.TrackCount++
			if lossless {
				ag.IsLossless = true
			}
			ag.TrackPaths = append(ag.TrackPaths, norm)

			// Artist aggregation
			arKey := strings.ToLower(artist)
			ar, ok := artistMap[arKey]
			if !ok {
				ar = &MusicArtistGroup{Name: artist, CoverPath: norm, TrackPaths: make([]string, 0)}
				artistMap[arKey] = ar
				artistAlbums[arKey] = map[string]bool{}
			}
			ar.TrackCount++
			ar.TrackPaths = append(ar.TrackPaths, norm)
			artistAlbums[arKey][strings.ToLower(album)] = true

			// Folder aggregation
			fg, ok := folderMap[dirNorm]
			if !ok {
				fg = &MusicFolderGroup{Path: dirNorm, Name: folderName, CoverPath: norm, TrackPaths: make([]string, 0)}
				folderMap[dirNorm] = fg
			}
			fg.TrackCount++
			fg.TrackPaths = append(fg.TrackPaths, norm)
		}

		sort.SliceStable(tracks, func(i, j int) bool {
			if tracks[i].DirPath != tracks[j].DirPath {
				return strings.ToLower(tracks[i].DirPath) < strings.ToLower(tracks[j].DirPath)
			}
			if tracks[i].TrackNum != tracks[j].TrackNum && tracks[i].TrackNum > 0 && tracks[j].TrackNum > 0 {
				return tracks[i].TrackNum < tracks[j].TrackNum
			}
			return strings.ToLower(tracks[i].Name) < strings.ToLower(tracks[j].Name)
		})

		albums := make([]MusicAlbumGroup, 0, len(albumMap))
		for _, a := range albumMap {
			albums = append(albums, *a)
		}
		sort.Slice(albums, func(i, j int) bool {
			if albums[i].TrackCount != albums[j].TrackCount {
				return albums[i].TrackCount > albums[j].TrackCount
			}
			return strings.ToLower(albums[i].Name) < strings.ToLower(albums[j].Name)
		})

		artists := make([]MusicArtistGroup, 0, len(artistMap))
		for k, a := range artistMap {
			a.AlbumCount = len(artistAlbums[k])
			artists = append(artists, *a)
		}
		sort.Slice(artists, func(i, j int) bool {
			if artists[i].TrackCount != artists[j].TrackCount {
				return artists[i].TrackCount > artists[j].TrackCount
			}
			return strings.ToLower(artists[i].Name) < strings.ToLower(artists[j].Name)
		})

		folders := make([]MusicFolderGroup, 0, len(folderMap))
		for _, f := range folderMap {
			folders = append(folders, *f)
		}
		sort.Slice(folders, func(i, j int) bool {
			return strings.ToLower(folders[i].Path) < strings.ToLower(folders[j].Path)
		})

		// Playlists (built-in "我喜欢的音乐" + persisted custom / NetEase imported playlists)
		favPaths := make([]string, 0)
		for _, tr := range tracks {
			if tr.IsFavorite {
				favPaths = append(favPaths, tr.RemotePath)
			}
		}
		plRows, _ := s.Store.ListPlaylists(ctx, siteID, "music")
		playlists := make([]MusicPlaylistView, 0, len(plRows)+1)
		favCover := ""
		if len(favPaths) > 0 {
			favCover = favPaths[0]
		}
		playlists = append(playlists, MusicPlaylistView{
			PlaylistID: "builtin_favorites",
			SiteID:     siteID,
			Name:       "我喜欢的音乐",
			TrackPaths: favPaths,
			CoverPath:  favCover,
			TrackCount: len(favPaths),
		})
		for _, pl := range plRows {
			var paths []string
			_ = json.Unmarshal([]byte(pl.TracksJSON), &paths)
			if paths == nil {
				paths = make([]string, 0)
			}
			cov := ""
			if len(paths) > 0 {
				cov = paths[0]
			}
			playlists = append(playlists, MusicPlaylistView{
				PlaylistID: pl.PlaylistID,
				SiteID:     pl.SiteID,
				Name:       pl.Name,
				TrackPaths: paths,
				CoverPath:  cov,
				TrackCount: len(paths),
				UpdatedAt:  pl.UpdatedAt,
			})
		}

		// Recent played tracks ordered newest first
		recent := make([]MusicTrackItem, 0)
		for _, tr := range tracks {
			if tr.LastPlayed > 0 {
				recent = append(recent, tr)
			}
		}
		sort.Slice(recent, func(i, j int) bool { return recent[i].LastPlayed > recent[j].LastPlayed })
		if len(recent) > 40 {
			recent = recent[:40]
		}

		_ = json.NewEncoder(w).Encode(map[string]any{
			"site_id":        siteID,
			"scopes":         musicScopes,
			"total_count":    len(tracks),
			"lossless_count": losslessCount,
			"favorite_count": len(favPaths),
			"tracks":         tracks,
			"albums":         albums,
			"artists":        artists,
			"folders":        folders,
			"playlists":      playlists,
			"recent":         recent,
			"melox_config":   s.loadMeloXConfig(),
		})
	})

	// 6. Toggle Music Favorite
	s.mux.HandleFunc("/v1/music/favorite", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		var req struct {
			SiteID     string `json:"site_id"`
			RemotePath string `json:"remote_path"`
			Favorited  bool   `json:"favorited"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 32*1024)).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		if strings.TrimSpace(req.SiteID) == "" {
			req.SiteID = "local-openlist"
		}
		norm := db.NormalizePath(req.RemotePath)
		err := s.localLibrary().SetFavorite(r.Context(), db.FavoriteRow{
			SiteID:     req.SiteID,
			RemotePath: norm,
			Kind:       "music",
			Deleted:    !req.Favorited,
			UpdatedAt:  float64(time.Now().Unix()),
		})
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "remote_path": norm, "favorited": req.Favorited})
	})

	// 7. Record Recently Played Track
	s.mux.HandleFunc("/v1/music/played", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		var req struct {
			SiteID      string  `json:"site_id"`
			RemotePath  string  `json:"remote_path"`
			PositionSec float64 `json:"position_sec"`
			DurationSec float64 `json:"duration_sec"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 32*1024)).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		if strings.TrimSpace(req.SiteID) == "" {
			req.SiteID = "local-openlist"
		}
		norm := db.NormalizePath(req.RemotePath)
		if err := s.localLibrary().UpsertProgress(r.Context(), db.PlaybackProgress{
			SiteID:      req.SiteID,
			RemotePath:  norm,
			Kind:        "music",
			PositionSec: req.PositionSec,
			DurationSec: req.DurationSec,
			DeviceID:    s.syncConfig().DeviceID,
			UpdatedAt:   float64(time.Now().Unix()),
		}); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
	})

	// 8. Custom Playlists CRUD (`/v1/music/playlists`)
	s.mux.HandleFunc("/v1/music/playlists", func(w http.ResponseWriter, r *http.Request) {
		ctx := r.Context()
		switch r.Method {
		case http.MethodGet:
			siteID := strings.TrimSpace(r.URL.Query().Get("site_id"))
			rows, err := s.Store.ListPlaylists(ctx, siteID, "music")
			if err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"playlists": rows})
		case http.MethodPost:
			var req struct {
				PlaylistID string   `json:"playlist_id,omitempty"`
				SiteID     string   `json:"site_id"`
				Name       string   `json:"name"`
				TrackPaths []string `json:"track_paths"`
			}
			if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			if strings.TrimSpace(req.SiteID) == "" {
				req.SiteID = "local-openlist"
			}
			if strings.TrimSpace(req.Name) == "" {
				http.Error(w, "playlist name required", http.StatusBadRequest)
				return
			}
			id := strings.TrimSpace(req.PlaylistID)
			if id == "" {
				id = "pl_" + strconv.FormatInt(time.Now().UnixNano(), 36)
			}
			clean := make([]string, 0, len(req.TrackPaths))
			seen := map[string]bool{}
			for _, p := range req.TrackPaths {
				np := db.NormalizePath(p)
				if np != "/" && !seen[np] {
					seen[np] = true
					clean = append(clean, np)
				}
			}
			rawJSON, _ := json.Marshal(clean)
			if err := s.localLibrary().UpsertPlaylist(ctx, db.PlaylistRow{
				PlaylistID: id,
				SiteID:     req.SiteID,
				Name:       strings.TrimSpace(req.Name),
				Kind:       "music",
				TracksJSON: string(rawJSON),
				UpdatedAt:  float64(time.Now().Unix()),
			}); err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "playlist_id": id, "count": len(clean)})
		case http.MethodDelete:
			id := strings.TrimSpace(r.URL.Query().Get("playlist_id"))
			if id == "" || id == "builtin_favorites" {
				http.Error(w, "invalid playlist_id", http.StatusBadRequest)
				return
			}
			if err := s.localLibrary().DeletePlaylist(ctx, id); err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "deleted": id})
		default:
			w.WriteHeader(http.StatusMethodNotAllowed)
		}
	})

	// 9. MeloX NetEase Cloud Music Playlist Importer (`/v1/music/playlists/import-netease`)
	//    Accepts a NetEase playlist URL or numeric ID, fetches its tracklist, matches against local OpenList library, and saves a playlist!
	s.mux.HandleFunc("/v1/music/playlists/import-netease", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		var req struct {
			SiteID string `json:"site_id"`
			Input  string `json:"input"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 32*1024)).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		if strings.TrimSpace(req.SiteID) == "" {
			req.SiteID = "local-openlist"
		}
		m := neteasePlIDRx.FindStringSubmatch(strings.TrimSpace(req.Input))
		if len(m) < 2 {
			http.Error(w, "请输入有效的网易云歌单链接或数字 ID", http.StatusBadRequest)
			return
		}
		plID := m[1]

		neReq, err := http.NewRequestWithContext(r.Context(), http.MethodGet, "https://music.163.com/api/v6/playlist/detail?id="+plID+"&n=500", nil)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		neReq.Header.Set("User-Agent", photosBrowserUA)
		neReq.Header.Set("Referer", "https://music.163.com/")
		resp, err := photosDirectHTTP.Do(neReq)
		if err != nil {
			http.Error(w, "请求网易云歌单失败："+err.Error(), http.StatusBadGateway)
			return
		}
		defer resp.Body.Close()
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
		var parsed struct {
			Code     int `json:"code"`
			Playlist struct {
				Name   string `json:"name"`
				Tracks []struct {
					Name string `json:"name"`
					Ar   []struct {
						Name string `json:"name"`
					} `json:"ar"`
				} `json:"tracks"`
			} `json:"playlist"`
		}
		if err := json.Unmarshal(body, &parsed); err != nil || parsed.Playlist.Name == "" {
			http.Error(w, "未能解析网易云歌单（可能为私密歌单或接口限流）", http.StatusBadGateway)
			return
		}

		// Match NetEase track names against user's scoped OpenList audio library
		ctx := r.Context()
		allScopes, _ := s.Store.ListScopes(ctx, req.SiteID, "")
		var libFiles []db.IndexedFile
		seen := map[string]bool{}
		for _, sc := range allScopes {
			if !isMusicScopeKind(sc.Kind) {
				continue
			}
			cursor := ""
			for {
				page, err := s.Store.QueryIndexedPaged(ctx, req.SiteID, sc.RootPath, musicAudioExts, cursor, 500)
				if err != nil {
					break
				}
				for _, f := range page.Items {
					if !f.IsDir && !seen[f.RemotePath] {
						seen[f.RemotePath] = true
						libFiles = append(libFiles, f)
					}
				}
				if !page.HasMore || page.NextCursor == "" {
					break
				}
				cursor = page.NextCursor
			}
		}

		matched := make([]string, 0)
		matchedSet := map[string]bool{}
		for _, nt := range parsed.Playlist.Tracks {
			qTitle := strings.ToLower(strings.TrimSpace(nt.Name))
			if qTitle == "" {
				continue
			}
			qArtist := ""
			if len(nt.Ar) > 0 {
				qArtist = strings.ToLower(strings.TrimSpace(nt.Ar[0].Name))
			}
			bestPath := ""
			bestScore := 0
			for _, lf := range libFiles {
				low := strings.ToLower(lf.Name)
				if strings.Contains(low, qTitle) {
					score := 2
					if qArtist != "" && strings.Contains(low, qArtist) {
						score = 4
					}
					if score > bestScore {
						bestScore = score
						bestPath = db.NormalizePath(lf.RemotePath)
					}
				}
			}
			if bestPath != "" && !matchedSet[bestPath] {
				matchedSet[bestPath] = true
				matched = append(matched, bestPath)
			}
		}

		saveID := "netease_" + plID
		rawJSON, _ := json.Marshal(matched)
		if err := s.localLibrary().UpsertPlaylist(ctx, db.PlaylistRow{
			PlaylistID: saveID,
			SiteID:     req.SiteID,
			Name:       "网易云 · " + parsed.Playlist.Name,
			Kind:       "music",
			TracksJSON: string(rawJSON),
			UpdatedAt:  float64(time.Now().Unix()),
		}); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":            true,
			"playlist_id":   saveID,
			"playlist_name": parsed.Playlist.Name,
			"remote_total":  len(parsed.Playlist.Tracks),
			"matched_count": len(matched),
		})
	})

	// 10. MeloX v0.8.1 Audio & Lyrics Config (`GET` / `POST /v1/music/melox-config`)
	s.mux.HandleFunc("/v1/music/melox-config", func(w http.ResponseWriter, r *http.Request) {
		switch r.Method {
		case http.MethodGet:
			_ = json.NewEncoder(w).Encode(s.loadMeloXConfig())
		case http.MethodPost:
			var cfg MeloXConfig
			if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 32*1024)).Decode(&cfg); err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			if err := s.saveMeloXConfig(cfg); err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "config": cfg})
		default:
			w.WriteHeader(http.StatusMethodNotAllowed)
		}
	})

	// 11. Disk-Cached Pure-Go Album Cover Engine (`/v1/music/cover`)
	//     Checks: Disk Cache -> Sibling cover.jpg/folder.jpg/<stem>.jpg -> 512 KiB Range ID3v2/FLAC/MP4 Embedded Art -> Procedural Apple Music SVG!
	s.mux.HandleFunc("/v1/music/cover", func(w http.ResponseWriter, r *http.Request) {
		if !s.musicAssetAuthorized(r) {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		q := r.URL.Query()
		siteID := strings.TrimSpace(q.Get("site_id"))
		if siteID == "" {
			siteID = "local-openlist"
		}
		remotePath := db.NormalizePath(q.Get("path"))
		if remotePath == "/" {
			http.Error(w, "missing path", http.StatusBadRequest)
			return
		}
		titleHint := q.Get("title")
		if titleHint == "" {
			titleHint = strings.TrimSuffix(path.Base(remotePath), path.Ext(remotePath))
		}

		cacheDir := filepath.Join(s.Store.DataDir(), "music-cover-cache")
		sum := sha256.Sum256([]byte("cov1|" + siteID + "|" + remotePath))
		hexKey := hex.EncodeToString(sum[:])
		cacheFile := filepath.Join(cacheDir, hexKey+".img")

		if data, err := os.ReadFile(cacheFile); err == nil && len(data) > 64 {
			w.Header().Set("Content-Type", detectPhotoContentType(data, "jpg"))
			w.Header().Set("Cache-Control", "public, max-age=604800, immutable")
			w.Header().Set("X-Glass-Cover-Cache", "HIT")
			_, _ = w.Write(data)
			return
		}

		waitCh, leader := acquireMusicCoverInflight(hexKey)
		if !leader {
			select {
			case <-waitCh:
				if data, err := os.ReadFile(cacheFile); err == nil && len(data) > 64 {
					w.Header().Set("Content-Type", detectPhotoContentType(data, "jpg"))
					w.Header().Set("Cache-Control", "public, max-age=604800, immutable")
					w.Header().Set("X-Glass-Cover-Cache", "HIT-COALESCED")
					_, _ = w.Write(data)
					return
				}
			case <-r.Context().Done():
				return
			}
			waitCh, leader = acquireMusicCoverInflight(hexKey)
			if !leader {
				writeProceduralCoverSVG(w, titleHint)
				return
			}
		}
		defer releaseMusicCoverInflight(hexKey, waitCh)

		select {
		case musicCoverSem <- struct{}{}:
			defer func() { <-musicCoverSem }()
		case <-r.Context().Done():
			return
		}

		olURL, olTok := s.resolveOpenListSession(siteID, "", "")
		olURL = strings.TrimRight(strings.TrimSpace(olURL), "/")
		var coverBytes []byte

		if olURL != "" {
			// Tier 1: Look for sibling cover image in indexed directory (zero extra list call!)
			dirNorm := db.NormalizePath(path.Dir(remotePath))
			stemLow := strings.ToLower(strings.TrimSuffix(path.Base(remotePath), path.Ext(remotePath)))
			if sibPage, err := s.Store.QueryIndexedPaged(r.Context(), siteID, dirNorm, []string{"jpg", "jpeg", "png", "webp"}, "", 100); err == nil {
				var bestSibling string
				for _, sf := range sibPage.Items {
					if db.NormalizePath(sf.DirPath) != dirNorm {
						continue
					}
					sn := strings.ToLower(strings.TrimSuffix(sf.Name, path.Ext(sf.Name)))
					if sn == stemLow {
						bestSibling = sf.RemotePath
						break
					}
					if bestSibling == "" && (sn == "cover" || sn == "folder" || sn == "front" || sn == "album" || sn == "albumart") {
						bestSibling = sf.RemotePath
					}
				}
				if bestSibling != "" {
					rawURL, thumbURL, sign := s.fetchOpenListFileMeta(r.Context(), olURL, olTok, bestSibling)
					for _, u := range uniqueNonEmpty(thumbURL, rawURL, buildOpenListProxyURL(olURL, bestSibling, sign)) {
						if b, ok := downloadPhotoBytes(r.Context(), u, olURL, olTok, 8<<20); ok {
							if resized, _, _, ok2 := buildResizedJpegThumbnail(b, 512); ok2 {
								coverBytes = resized
							} else {
								coverBytes = b
							}
							break
						}
					}
				}
			}

			// Tier 2: Bounded 512 KiB HTTP Range header read -> pure-Go ID3v2 / FLAC / MP4 embedded cover + tags!
			if len(coverBytes) < 64 {
				rawURL, _, sign := s.fetchOpenListFileMeta(r.Context(), olURL, olTok, remotePath)
				proxyURL := buildOpenListProxyURL(olURL, remotePath, sign)
				for _, u := range uniqueNonEmpty(rawURL, proxyURL) {
					req, err := http.NewRequestWithContext(r.Context(), http.MethodGet, u, nil)
					if err != nil {
						continue
					}
					req.Header.Set("User-Agent", photosBrowserUA)
					req.Header.Set("Range", "bytes=0-524287")
					if olTok != "" && strings.HasPrefix(u, olURL) {
						req.Header.Set("Authorization", olTok)
					}
					resp, err := photosDirectHTTP.Do(req)
					if err != nil {
						continue
					}
					if resp.StatusCode == http.StatusOK || resp.StatusCode == http.StatusPartialContent {
						hdr, _ := io.ReadAll(io.LimitReader(resp.Body, 524288))
						resp.Body.Close()
						meta := extractAudioHeaderMeta(hdr, path.Base(remotePath))
						if meta.Title != "" || meta.Artist != "" || meta.Album != "" {
							var trkPtr *int
							if meta.TrackNum > 0 {
								n := meta.TrackNum
								trkPtr = &n
							}
							_ = s.Store.UpsertAssetTag(r.Context(), db.AssetTag{
								SiteID:     siteID,
								RemotePath: remotePath,
								Kind:       "music",
								Title:      meta.Title,
								Artist:     meta.Artist,
								Album:      meta.Album,
								TrackNum:   trkPtr,
								UpdatedAt:  float64(time.Now().Unix()),
							})
						}
						if len(meta.CoverBytes) > 64 {
							if resized, _, _, ok2 := buildResizedJpegThumbnail(meta.CoverBytes, 512); ok2 {
								coverBytes = resized
							} else {
								coverBytes = meta.CoverBytes
							}
						}
						break
					}
					resp.Body.Close()
				}
			}
		}

		if len(coverBytes) > 64 {
			_ = os.MkdirAll(cacheDir, 0o755)
			tmp := cacheFile + "." + strconv.FormatInt(time.Now().UnixNano(), 36) + ".tmp"
			if os.WriteFile(tmp, coverBytes, 0o644) == nil {
				_ = os.Rename(tmp, cacheFile)
			}
			w.Header().Set("Content-Type", detectPhotoContentType(coverBytes, "jpg"))
			w.Header().Set("Cache-Control", "public, max-age=604800, immutable")
			w.Header().Set("X-Glass-Cover-Cache", "MISS")
			_, _ = w.Write(coverBytes)
			return
		}

		writeProceduralCoverSVG(w, titleHint)
	})

	// 12. Unified Lyrics Resolver (`/v1/music/lyrics/resolve`):
	//     1) Sibling `.lrc` / `.ttml` / `.yrc` in same OpenList folder FIRST
	//     2) Disk cache
	//     3) NetEase YRC verbatim syllable karaoke + bilingual translation -> QQ Music -> LRCLIB (toggleable!)
	s.mux.HandleFunc("/v1/music/lyrics/resolve", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		siteID := strings.TrimSpace(q.Get("site_id"))
		if siteID == "" {
			siteID = "local-openlist"
		}
		remotePath := db.NormalizePath(q.Get("path"))
		artist := strings.TrimSpace(q.Get("artist"))
		title := strings.TrimSpace(q.Get("title"))
		if title == "" && remotePath != "/" {
			a, t := guessTrackArtistTitle(path.Base(remotePath))
			title = t
			if artist == "" {
				artist = a
			}
		}
		if strings.EqualFold(artist, "未知歌手") {
			artist = ""
		}

		cacheDir := filepath.Join(s.Store.DataDir(), "music-lyrics-cache")
		sum := sha256.Sum256([]byte("lrc2|" + siteID + "|" + remotePath + "|" + artist + "|" + title))
		cacheFile := filepath.Join(cacheDir, hex.EncodeToString(sum[:])+".json")
		if raw, err := os.ReadFile(cacheFile); err == nil && len(raw) > 10 {
			_, _ = w.Write(raw)
			return
		}

		olURL, olTok := s.resolveOpenListSession(siteID, "", "")
		olURL = strings.TrimRight(strings.TrimSpace(olURL), "/")

		// Step 1: Check indexed sibling .lrc / .ttml / .yrc in the exact same directory
		if olURL != "" && remotePath != "/" {
			dirNorm := db.NormalizePath(path.Dir(remotePath))
			stemLow := strings.ToLower(strings.TrimSuffix(path.Base(remotePath), path.Ext(remotePath)))
			if sibPage, err := s.Store.QueryIndexedPaged(r.Context(), siteID, dirNorm, []string{"lrc", "ttml", "yrc"}, "", 200); err == nil {
				for _, sf := range sibPage.Items {
					if db.NormalizePath(sf.DirPath) != dirNorm {
						continue
					}
					sn := strings.ToLower(strings.TrimSuffix(sf.Name, path.Ext(sf.Name)))
					if sn != stemLow {
						continue
					}
					rawURL, _, sign := s.fetchOpenListFileMeta(r.Context(), olURL, olTok, sf.RemotePath)
					for _, u := range uniqueNonEmpty(rawURL, buildOpenListProxyURL(olURL, sf.RemotePath, sign)) {
						if b, ok := downloadPhotoBytes(r.Context(), u, olURL, olTok, 1<<20); ok {
							lines := lyrics.ParseAny(string(b), "")
							if len(lines) > 0 {
								hasK := false
								for _, ln := range lines {
									if len(ln.Syllables) > 0 {
										hasK = true
										break
									}
								}
								res := lyrics.Result{Source: "sibling_lrc", HasKaraoke: hasK, Lines: lines}
								out, _ := json.Marshal(res)
								_ = os.MkdirAll(cacheDir, 0o755)
								_ = os.WriteFile(cacheFile, out, 0o644)
								_, _ = w.Write(out)
								return
							}
						}
					}
				}
			}
		}

		// Step 2: Online NetEase YRC + QQ Music + LRCLIB (honoring MeloX config toggle!)
		cfg := s.loadMeloXConfig()
		if !cfg.LyricsAutoFetch && q.Get("force") != "1" {
			_ = json.NewEncoder(w).Encode(lyrics.Result{Source: "disabled", Lines: make([]lyrics.Line, 0)})
			return
		}
		res := s.Lyrics.FetchOnline(r.Context(), artist, title, cfg.LyricsPreferYRC)
		if res.Lines == nil {
			res.Lines = make([]lyrics.Line, 0)
		}
		out, _ := json.Marshal(res)
		if len(res.Lines) > 0 {
			_ = os.MkdirAll(cacheDir, 0o755)
			_ = os.WriteFile(cacheFile, out, 0o644)
		}
		_, _ = w.Write(out)
	})
}

func acquireMusicCoverInflight(key string) (chan struct{}, bool) {
	musicCoverMu.Lock()
	defer musicCoverMu.Unlock()
	if ch, ok := musicCoverInflight[key]; ok {
		return ch, false
	}
	ch := make(chan struct{})
	musicCoverInflight[key] = ch
	return ch, true
}

func releaseMusicCoverInflight(key string, ch chan struct{}) {
	musicCoverMu.Lock()
	if musicCoverInflight[key] == ch {
		delete(musicCoverInflight, key)
	}
	musicCoverMu.Unlock()
	close(ch)
}

func writeProceduralCoverSVG(w http.ResponseWriter, title string) {
	palettes := [][3]string{
		{"#fa2d48", "#8b5cf6", "#1e1b4b"},
		{"#0ea5e9", "#6366f1", "#0f172a"},
		{"#f97316", "#ec4899", "#3b0764"},
		{"#10b981", "#0284c7", "#064e3b"},
		{"#eab308", "#ef4444", "#451a03"},
		{"#a855f7", "#3b82f6", "#1e1b4b"},
	}
	sum := sha256.Sum256([]byte(title))
	p := palettes[int(sum[0])%len(palettes)]
	escTitle := strings.NewReplacer("&", "&amp;", "<", "&lt;", ">", "&gt;", "\"", "&quot;").Replace(title)
	runes := []rune(escTitle)
	if len(runes) > 16 {
		escTitle = string(runes[:16]) + "…"
	}
	svg := fmt.Sprintf(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 360 360">
<defs>
  <linearGradient id="g" x1="0" y1="0" x2="1" y2="1">
    <stop offset="0%%" stop-color="%s"/>
    <stop offset="55%%" stop-color="%s"/>
    <stop offset="100%%" stop-color="%s"/>
  </linearGradient>
  <radialGradient id="glow" cx="28%%" cy="24%%" r="65%%">
    <stop offset="0%%" stop-color="rgba(255,255,255,0.34)"/>
    <stop offset="100%%" stop-color="rgba(255,255,255,0)"/>
  </radialGradient>
</defs>
<rect width="360" height="360" fill="url(#g)"/>
<rect width="360" height="360" fill="url(#glow)"/>
<circle cx="180" cy="152" r="64" fill="rgba(255,255,255,0.12)" stroke="rgba(255,255,255,0.28)" stroke-width="2"/>
<path d="M168 184a16 16 0 1 1-8-14v-46l48-12v56a16 16 0 1 1-8-14v-28l-32 8v50z" fill="#ffffff"/>
<text x="180" y="294" text-anchor="middle" fill="rgba(255,255,255,0.92)" font-family="-apple-system,PingFang SC,Segoe UI,sans-serif" font-size="22" font-weight="700">%s</text>
</svg>`, p[0], p[1], p[2], escTitle)
	w.Header().Set("Content-Type", "image/svg+xml; charset=utf-8")
	w.Header().Set("Cache-Control", "public, max-age=86400")
	_, _ = w.Write([]byte(svg))
}
