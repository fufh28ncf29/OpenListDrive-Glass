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
	"math"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"regexp"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/renamer"
)

//go:embed photos_ui.html
var photosPage []byte

const photosBrowserUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

var (
	photosFilenameDateRx = regexp.MustCompile(`(?:^|[^0-9])((?:19|20)[0-9]{2})[-_.]?([01][0-9])[-_.]?([0-3][0-9])(?:[ T_.-]+([0-2][0-9])[-_.]?([0-5][0-9])[-_.]?([0-5][0-9]))?(?:[^0-9]|$)`)
	photosImageExtSet    = map[string]bool{"jpg": true, "jpeg": true, "png": true, "heic": true, "heif": true, "webp": true, "gif": true, "bmp": true, "avif": true, "dng": true}
	photosVideoExtSet    = map[string]bool{"mp4": true, "mov": true, "m4v": true, "mkv": true, "webm": true}
	photosHeifExtSet     = map[string]bool{"heic": true, "heif": true, "dng": true}

	photosDirectHTTP = &http.Client{
		Timeout: 25 * time.Second,
		Transport: &http.Transport{
			Proxy:                 proxyUnlessLocalhostOrLAN,
			MaxIdleConns:          32,
			MaxIdleConnsPerHost:   16,
			IdleConnTimeout:       60 * time.Second,
			ResponseHeaderTimeout: 20 * time.Second,
		},
	}

	// Dedicated streaming client for full-resolution original photos (NO total body timeout so 20MB+ files never abort mid-stream!)
	photosStreamHTTP = &http.Client{
		Timeout: 0,
		Transport: &http.Transport{
			Proxy:                 proxyUnlessLocalhostOrLAN,
			MaxIdleConns:          24,
			MaxIdleConnsPerHost:   12,
			IdleConnTimeout:       60 * time.Second,
			ResponseHeaderTimeout: 30 * time.Second,
		},
	}

	photosThumbSem   = make(chan struct{}, 12)
	photosFfmpegSem  = make(chan struct{}, 3)
	photosInflightMu sync.Mutex
	photosInflight   = map[string]chan struct{}{}
)

func proxyUnlessLocalhostOrLAN(req *http.Request) (*url.URL, error) {
	host := req.URL.Hostname()
	if host == "" || strings.EqualFold(host, "localhost") || host == "127.0.0.1" || host == "::1" {
		return nil, nil
	}
	if ip := net.ParseIP(host); ip != nil && (ip.IsLoopback() || ip.IsPrivate() || ip.IsLinkLocalUnicast()) {
		return nil, nil
	}
	return http.ProxyFromEnvironment(req)
}

func (s *Server) photosKey() string {
	hash := sha256.Sum256([]byte("glass-photos:" + s.Token))
	return hex.EncodeToString(hash[:])
}

func (s *Server) authorizedPhotos(reqPath, token string) bool {
	if strings.HasPrefix(reqPath, "/v1/photos/") ||
		reqPath == "/v1/favorites" ||
		reqPath == "/v1/scopes" {
		return subtle.ConstantTimeCompare([]byte(token), []byte(s.photosKey())) == 1
	}
	return false
}

func (s *Server) photosImgAuthorized(r *http.Request) bool {
	if s.Token == "" {
		return true
	}
	k := strings.TrimSpace(r.URL.Query().Get("k"))
	if k != "" && subtle.ConstantTimeCompare([]byte(k), []byte(s.photosKey())) == 1 {
		return true
	}
	got := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
	if got == s.Token || subtle.ConstantTimeCompare([]byte(got), []byte(s.photosKey())) == 1 {
		return true
	}
	return false
}

func isPhotosScopeKind(kind string) bool {
	k := strings.ToLower(strings.TrimSpace(kind))
	return k == "photos" || k == "photo" || k == "album"
}

func fileExtLower(name string) string {
	ext := strings.ToLower(path.Ext(name))
	return strings.TrimPrefix(ext, ".")
}

func parsePhotoTakenUnix(name string, modified float64) int64 {
	if m := photosFilenameDateRx.FindStringSubmatch(name); len(m) >= 4 {
		y, _ := strconv.Atoi(m[1])
		mo, _ := strconv.Atoi(m[2])
		d, _ := strconv.Atoi(m[3])
		if y >= 1970 && y <= 2100 && mo >= 1 && mo <= 12 && d >= 1 && d <= 31 {
			hh, mm, ss := 12, 0, 0
			if len(m) >= 7 && m[4] != "" {
				if h, err := strconv.Atoi(m[4]); err == nil && h >= 0 && h <= 23 {
					hh = h
				}
				if mn, err := strconv.Atoi(m[5]); err == nil && mn >= 0 && mn <= 59 {
					mm = mn
				}
				if sc, err := strconv.Atoi(m[6]); err == nil && sc >= 0 && sc <= 59 {
					ss = sc
				}
			}
			t := time.Date(y, time.Month(mo), d, hh, mm, ss, 0, time.Local)
			if t.Unix() > 0 {
				return t.Unix()
			}
		}
	}
	if modified > 0 {
		return int64(modified)
	}
	return time.Now().Unix()
}

type PhotoFeedItem struct {
	ID              string  `json:"id"`
	SiteID          string  `json:"site_id"`
	RemotePath      string  `json:"remote_path"`
	DirPath         string  `json:"dir_path"`
	Name            string  `json:"name"`
	Size            int64   `json:"size"`
	Modified        int64   `json:"modified"`
	TakenUnix       int64   `json:"taken_unix"`
	DateKey         string  `json:"date_key"`
	MonthKey        string  `json:"month_key"`
	Year            int     `json:"year"`
	Weekday         string  `json:"weekday"`
	IsVideo         bool    `json:"is_video"`
	IsLivePhoto     bool    `json:"is_live"`
	PairedVideoPath string  `json:"paired_video_path,omitempty"`
	PairedVideoName string  `json:"paired_video_name,omitempty"`
	PairedVideoSign string  `json:"paired_video_sign,omitempty"`
	PairedVideoSize int64   `json:"paired_video_size,omitempty"`
	IsFavorite      bool    `json:"is_favorite"`
	Sign            string  `json:"sign,omitempty"`
	Aspect          float64 `json:"aspect"`
	Width           int     `json:"width,omitempty"`
	Height          int     `json:"height,omitempty"`
	Ext             string  `json:"ext"`
}

type PhotoFolderCard struct {
	Path       string   `json:"path"`
	Name       string   `json:"name"`
	Count      int      `json:"count"`
	CoverPaths []string `json:"cover_paths"`
}

type PhotoMemoryCard struct {
	ID        string          `json:"id"`
	Title     string          `json:"title"`
	Subtitle  string          `json:"subtitle"`
	CoverPath string          `json:"cover_path"`
	ItemPaths []string        `json:"item_paths"`
	Count     int             `json:"count"`
	Sample    []PhotoFeedItem `json:"items,omitempty"`
}

func (s *Server) registerPhotosHub() {
	// 1. Unified Apple Liquid Glass × Immich Photos Hub SPA
	s.mux.HandleFunc("/v1/photos-ui", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Header().Set("Referrer-Policy", "no-referrer")
		w.Header().Set("Cache-Control", "no-store")
		_, _ = w.Write(photosPage)
	})

	// 2. Native Client Bootstrap: seamlessly absorbs OpenList session, existing photo scopes & indexed files
	s.mux.HandleFunc("/v1/photos/bootstrap", func(w http.ResponseWriter, r *http.Request) {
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
			if isPhotosScopeKind(es.Kind) {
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
			sc.Kind = "photos"
			if strings.TrimSpace(sc.ScopeID) == "" {
				sum := sha256.Sum256([]byte("photos|" + req.SiteID + "|" + strings.ToLower(normRoot)))
				sc.ScopeID = "photos_" + hex.EncodeToString(sum[:8])
			}
			if strings.TrimSpace(sc.Label) == "" {
				base := path.Base(normRoot)
				if base == "/" || base == "." || base == "" {
					base = "云端相册"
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

		s.logDiag("INFO", "Photos", fmt.Sprintf("Bootstrap site=%s scopes_added=%d files_imported=%d", req.SiteID, scopesSaved, filesSaved))
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":             true,
			"site_id":        req.SiteID,
			"scopes_added":   scopesSaved,
			"files_imported": filesSaved,
		})
	})

	// 3. Built-in Live OpenList Cloud Directory Picker for Photos (`/v1/photos/openlist/ls`)
	s.mux.HandleFunc("/v1/photos/openlist/ls", func(w http.ResponseWriter, r *http.Request) {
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
		if olURL == "" {
			http.Error(w, "OpenList 会话尚未连接，请先在首页连接站点", http.StatusServiceUnavailable)
			return
		}
		dir := db.NormalizePath(req.DirPath)
		olClient := renamer.NewOpenListClient(olURL, olTok)
		olClient.HTTP = photosDirectHTTP
		entries, err := olClient.ListDir(r.Context(), dir)
		if err != nil {
			s.logDiag("WARN", "Photos", fmt.Sprintf("openlist/ls failed dir=%s err=%v", dir, err))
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
		photoCount := 0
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
			} else {
				ext := fileExtLower(e.Name)
				if photosImageExtSet[ext] || photosVideoExtSet[ext] {
					photoCount++
				}
			}
		}
		sort.Slice(dirs, func(i, j int) bool { return strings.ToLower(dirs[i].Name) < strings.ToLower(dirs[j].Name) })
		_ = json.NewEncoder(w).Encode(map[string]any{
			"dir_path":    dir,
			"dirs":        dirs,
			"photo_count": photoCount,
		})
	})

	// 4. Add / Refresh / Delete Explicit Photo Scope (NEVER auto-scans entire cloud drive!)
	s.mux.HandleFunc("/v1/photos/sync-scope", func(w http.ResponseWriter, r *http.Request) {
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
			s.logDiag("INFO", "Photos", fmt.Sprintf("Deleted photo scope=%s", req.ScopeID))
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "deleted": req.ScopeID})
			return
		}

		normRoot := db.NormalizePath(req.RootPath)
		scopeID := strings.TrimSpace(req.ScopeID)
		if scopeID == "" {
			sum := sha256.Sum256([]byte("photos|" + req.SiteID + "|" + strings.ToLower(normRoot)))
			scopeID = "photos_" + hex.EncodeToString(sum[:8])
		}
		label := strings.TrimSpace(req.Label)
		if label == "" {
			base := path.Base(normRoot)
			if base == "/" || base == "." || base == "" {
				base = "云端相册"
			}
			label = base
		}
		if err := s.localLibrary().UpsertScope(ctx, db.LibraryScope{
			ScopeID:  scopeID,
			SiteID:   req.SiteID,
			RootPath: normRoot,
			Kind:     "photos",
			Label:    label,
		}); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}

		olURL, olTok := s.resolveOpenListSession(req.SiteID, req.OpenListURL, req.OpenListToken)
		scannedDirs := 0
		discovered := 0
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
					s.logDiag("WARN", "Photos", fmt.Sprintf("Sync list failed dir=%s err=%v", dir, err))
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
					if !photosImageExtSet[ext] && !photosVideoExtSet[ext] {
						continue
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
					discovered++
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

		s.logDiag("INFO", "Photos", fmt.Sprintf("Synced scope=%s root=%s dirs=%d media=%d", scopeID, normRoot, scannedDirs, discovered))
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":           true,
			"scope_id":     scopeID,
			"root_path":    normRoot,
			"scanned_dirs": scannedDirs,
			"discovered":   discovered,
		})
	})

	// 5. Unified Photo Feed (Scoped, Live-Photo Paired, Favorite-Aware, Immich Memories + Folder Summary)
	s.mux.HandleFunc("/v1/photos/feed", func(w http.ResponseWriter, r *http.Request) {
		ctx := r.Context()
		q := r.URL.Query()
		siteID := strings.TrimSpace(q.Get("site_id"))
		if siteID == "" {
			siteID = "local-openlist"
		}
		searchQ := strings.ToLower(strings.TrimSpace(q.Get("q")))
		filterKind := strings.ToLower(strings.TrimSpace(q.Get("kind"))) // all|photo|video|live|motion|favorites
		folderFilter := strings.TrimSpace(q.Get("folder"))

		allScopes, _ := s.Store.ListScopes(ctx, siteID, "")
		photoScopes := make([]db.LibraryScope, 0)
		for _, sc := range allScopes {
			if isPhotosScopeKind(sc.Kind) {
				photoScopes = append(photoScopes, sc)
			}
		}

		favRows, _ := s.Store.ListFavorites(ctx, siteID, "photo")
		favSet := make(map[string]bool, len(favRows))
		for _, fr := range favRows {
			if fr.Deleted {
				continue
			}
			favSet[db.NormalizePath(fr.RemotePath)] = true
		}

		// Load all indexed media STRICTLY inside explicit photoScopes (never crawls full cloud drive!)
		seenPath := map[string]bool{}
		var rawFiles []db.IndexedFile
		for _, sc := range photoScopes {
			cursor := ""
			for {
				page, err := s.Store.QueryIndexedPaged(ctx, siteID, sc.RootPath, photoMediaExts, cursor, 500)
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

		// Detect Apple Live Photos strictly within the SAME directory (always derived from RemotePath,
		// NEVER trusting potentially stale DirPath!) with matching stem, .mov <= 20 MiB, and timestamp within 24h
		// so standalone videos with reused IMG_xxxx stems NEVER mis-pair with unrelated photos!
		movByStem := map[string]db.IndexedFile{}
		for _, f := range rawFiles {
			if fileExtLower(f.Name) == "mov" && f.Size > 0 && f.Size <= 20*1024*1024 {
				normPath := db.NormalizePath(f.RemotePath)
				exactDir := db.NormalizePath(path.Dir(normPath))
				stem := strings.TrimSuffix(f.Name, path.Ext(f.Name))
				key := strings.ToLower(exactDir + "|" + stem)
				movByStem[key] = f
			}
		}
		pairedMovPaths := map[string]bool{}
		pairedVideoByImg := map[string]db.IndexedFile{}
		for _, f := range rawFiles {
			ext := fileExtLower(f.Name)
			if !photosImageExtSet[ext] {
				continue
			}
			normPath := db.NormalizePath(f.RemotePath)
			exactDir := db.NormalizePath(path.Dir(normPath))
			stem := strings.TrimSuffix(f.Name, path.Ext(f.Name))
			key := strings.ToLower(exactDir + "|" + stem)
			if mov, ok := movByStem[key]; ok {
				// Guard against pairing a photo and video taken days/years apart that share an IMG_xxxx counter
				if f.Modified > 0 && mov.Modified > 0 && math.Abs(f.Modified-mov.Modified) > 86400 {
					continue
				}
				movNorm := db.NormalizePath(mov.RemotePath)
				pairedMovPaths[movNorm] = true
				pairedVideoByImg[normPath] = mov
			}
		}

		weekdays := [...]string{"周日", "周一", "周二", "周三", "周四", "周五", "周六"}
		allItems := make([]PhotoFeedItem, 0, len(rawFiles))
		folderMap := map[string]*PhotoFolderCard{}

		for _, f := range rawFiles {
			norm := db.NormalizePath(f.RemotePath)
			if pairedMovPaths[norm] {
				continue
			}
			ext := fileExtLower(f.Name)
			isVid := photosVideoExtSet[ext]
			pairedMov, isLive := pairedVideoByImg[norm]
			pairedVidPath := ""
			pairedVidName := ""
			pairedVidSign := ""
			var pairedVidSize int64
			if isLive {
				pairedVidPath = db.NormalizePath(pairedMov.RemotePath)
				pairedVidName = pairedMov.Name
				pairedVidSign = pairedMov.Sign
				pairedVidSize = pairedMov.Size
			}
			takenUnix := parsePhotoTakenUnix(f.Name, f.Modified)
			lt := time.Unix(takenUnix, 0).Local()
			dirNorm := db.NormalizePath(path.Dir(norm))

			aspect := 1.33
			if isVid {
				aspect = 1.77
			}

			item := PhotoFeedItem{
				ID:              siteID + "::" + norm,
				SiteID:          siteID,
				RemotePath:      norm,
				DirPath:         dirNorm,
				Name:            f.Name,
				Size:            f.Size,
				Modified:        int64(f.Modified),
				TakenUnix:       takenUnix,
				DateKey:         lt.Format("2006-01-02"),
				MonthKey:        lt.Format("2006-01"),
				Year:            lt.Year(),
				Weekday:         weekdays[lt.Weekday()],
				IsVideo:         isVid,
				IsLivePhoto:     isLive,
				PairedVideoPath: pairedVidPath,
				PairedVideoName: pairedVidName,
				PairedVideoSign: pairedVidSign,
				PairedVideoSize: pairedVidSize,
				IsFavorite:      favSet[norm],
				Sign:            f.Sign,
				Aspect:          aspect,
				Ext:             ext,
			}

			// Folder summary across full library
			fc, ok := folderMap[dirNorm]
			if !ok {
				fn := path.Base(dirNorm)
				if fn == "/" || fn == "." || fn == "" {
					fn = "根目录"
				}
				fc = &PhotoFolderCard{Path: dirNorm, Name: fn}
				folderMap[dirNorm] = fc
			}
			fc.Count++
			if len(fc.CoverPaths) < 4 {
				fc.CoverPaths = append(fc.CoverPaths, norm)
			}

			// Apply active filter
			if folderFilter != "" && !strings.EqualFold(dirNorm, db.NormalizePath(folderFilter)) {
				continue
			}
			switch filterKind {
			case "photo":
				if isVid {
					continue
				}
			case "video":
				if !isVid {
					continue
				}
			case "live":
				if !isLive {
					continue
				}
			case "motion":
				if !isVid && !isLive {
					continue
				}
			case "favorites", "fav":
				if !item.IsFavorite {
					continue
				}
			}
			if searchQ != "" {
				hay := strings.ToLower(item.Name + " " + item.DirPath + " " + item.DateKey)
				if !strings.Contains(hay, searchQ) {
					continue
				}
			}
			allItems = append(allItems, item)
		}

		sort.SliceStable(allItems, func(i, j int) bool {
			if allItems[i].TakenUnix != allItems[j].TakenUnix {
				return allItems[i].TakenUnix > allItems[j].TakenUnix
			}
			return allItems[i].RemotePath < allItems[j].RemotePath
		})

		folders := make([]PhotoFolderCard, 0, len(folderMap))
		for _, fc := range folderMap {
			folders = append(folders, *fc)
		}
		sort.Slice(folders, func(i, j int) bool {
			return strings.ToLower(folders[i].Path) < strings.ToLower(folders[j].Path)
		})

		// Build Immich "往年今日 & 月度精选" Memories
		now := time.Now()
		memories := make([]PhotoMemoryCard, 0)
		if len(allItems) >= 4 && searchQ == "" && folderFilter == "" && (filterKind == "" || filterKind == "all") {
			onDayByYear := map[int][]PhotoFeedItem{}
			for _, it := range allItems {
				lt := time.Unix(it.TakenUnix, 0).Local()
				if int(lt.Month()) == int(now.Month()) && lt.Day() == now.Day() && lt.Year() < now.Year() {
					onDayByYear[lt.Year()] = append(onDayByYear[lt.Year()], it)
				}
			}
			var yrs []int
			for y := range onDayByYear {
				yrs = append(yrs, y)
			}
			sort.Sort(sort.Reverse(sort.IntSlice(yrs)))
			for _, y := range yrs {
				if len(memories) >= 6 {
					break
				}
				grp := onDayByYear[y]
				paths := make([]string, 0, len(grp))
				for _, g := range grp {
					paths = append(paths, g.RemotePath)
				}
				memories = append(memories, PhotoMemoryCard{
					ID:        fmt.Sprintf("otd_%d", y),
					Title:     fmt.Sprintf("%d 年今日", y),
					Subtitle:  fmt.Sprintf("%d 项珍藏回忆", len(grp)),
					CoverPath: grp[0].RemotePath,
					ItemPaths: paths,
					Count:     len(grp),
				})
			}

			if len(memories) < 4 {
				byMonth := map[string][]PhotoFeedItem{}
				var mOrder []string
				for _, it := range allItems {
					if _, ok := byMonth[it.MonthKey]; !ok {
						mOrder = append(mOrder, it.MonthKey)
					}
					if len(byMonth[it.MonthKey]) < 40 {
						byMonth[it.MonthKey] = append(byMonth[it.MonthKey], it)
					}
				}
				for _, mk := range mOrder {
					if len(memories) >= 6 {
						break
					}
					grp := byMonth[mk]
					if len(grp) < 2 {
						continue
					}
					parts := strings.Split(mk, "-")
					title := mk + " 精选"
					if len(parts) == 2 {
						mNum, _ := strconv.Atoi(parts[1])
						title = fmt.Sprintf("%s年%d月精选", parts[0], mNum)
					}
					paths := make([]string, 0, len(grp))
					for _, g := range grp {
						paths = append(paths, g.RemotePath)
					}
					memories = append(memories, PhotoMemoryCard{
						ID:        "mon_" + mk,
						Title:     title,
						Subtitle:  fmt.Sprintf("%d 项精选", len(grp)),
						CoverPath: grp[0].RemotePath,
						ItemPaths: paths,
						Count:     len(grp),
					})
				}
			}
		}

		// Cache telemetry
		cachedCount, cachedBytes := s.photoThumbCacheStats()

		_ = json.NewEncoder(w).Encode(map[string]any{
			"site_id":      siteID,
			"scopes":       photoScopes,
			"total_count":  len(allItems),
			"items":        allItems,
			"folders":      folders,
			"memories":     memories,
			"cache_count":  cachedCount,
			"cache_bytes":  cachedBytes,
			"has_ffmpeg":   findBundledFFmpeg() != "",
		})
	})

	// 6. Toggle Photo Favorite
	s.mux.HandleFunc("/v1/photos/favorite", func(w http.ResponseWriter, r *http.Request) {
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
		if req.SiteID == "" {
			req.SiteID = "local-openlist"
		}
		norm := db.NormalizePath(req.RemotePath)
		err := s.localLibrary().SetFavorite(r.Context(), db.FavoriteRow{
			SiteID:     req.SiteID,
			RemotePath: norm,
			Kind:       "photo",
			Deleted:    !req.Favorited,
			UpdatedAt:  float64(time.Now().Unix()),
		})
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "remote_path": norm, "favorited": req.Favorited})
	})

	// 7. HIGH-PERFORMANCE SERVER-SIDE RESIZED DISK-CACHED THUMBNAIL ENGINE (`/v1/photos/thumb`)
	//    Solves the Windows Photos no-thumbnail & 15MB-per-tile slowness permanently across all 4 platforms!
	s.mux.HandleFunc("/v1/photos/thumb", func(w http.ResponseWriter, r *http.Request) {
		if !s.photosImgAuthorized(r) {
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
		width, _ := strconv.Atoi(q.Get("w"))
		if width <= 0 {
			width = 380
		}
		if width > 640 {
			width = 640
		}
		sigHint := q.Get("m")

		// v3 key invalidates any legacy raw-HEIC bytes accidentally cached by v2 on Windows/Android!
		cacheDir := filepath.Join(s.Store.DataDir(), "photos-thumb-cache")
		cacheKey := fmt.Sprintf("v3|%s|%s|%s|%d", siteID, remotePath, sigHint, width)
		sum := sha256.Sum256([]byte(cacheKey))
		hexKey := hex.EncodeToString(sum[:])
		cacheFile := filepath.Join(cacheDir, hexKey+".jpg")

		if data, err := os.ReadFile(cacheFile); err == nil && len(data) > 64 {
			w.Header().Set("Content-Type", detectPhotoContentType(data, fileExtLower(remotePath)))
			w.Header().Set("Cache-Control", "public, max-age=604800, immutable")
			w.Header().Set("X-Glass-Thumb-Cache", "HIT")
			_, _ = w.Write(data)
			return
		}

		// Singleflight dedup for identical concurrent requests
		waitCh, leader := acquirePhotoInflight(hexKey)
		if !leader {
			select {
			case <-waitCh:
				if data, err := os.ReadFile(cacheFile); err == nil && len(data) > 64 {
					w.Header().Set("Content-Type", detectPhotoContentType(data, fileExtLower(remotePath)))
					w.Header().Set("Cache-Control", "public, max-age=604800, immutable")
					w.Header().Set("X-Glass-Thumb-Cache", "HIT-COALESCED")
					_, _ = w.Write(data)
					return
				}
			case <-r.Context().Done():
				return
			}
			// Re-acquire as leader if previous failed
			waitCh, leader = acquirePhotoInflight(hexKey)
			if !leader {
				http.Error(w, "thumbnail busy", http.StatusServiceUnavailable)
				return
			}
		}
		defer releasePhotoInflight(hexKey, waitCh)

		select {
		case photosThumbSem <- struct{}{}:
			defer func() { <-photosThumbSem }()
		case <-r.Context().Done():
			return
		}

		olURL, olTok := s.resolveOpenListSession(siteID, "", "")
		olURL = strings.TrimRight(strings.TrimSpace(olURL), "/")
		if olURL == "" {
			s.logDiag("WARN", "PhotosThumb", "no active openlist session for "+remotePath)
			http.Error(w, "no active openlist session", http.StatusServiceUnavailable)
			return
		}

		ext := fileExtLower(remotePath)
		isVid := photosVideoExtSet[ext]
		isHeif := photosHeifExtSet[ext]

		rawURL, freshThumb, sign := s.fetchOpenListFileMeta(r.Context(), olURL, olTok, remotePath)
		proxyURL := buildOpenListProxyURL(olURL, remotePath, sign)

		var outBytes []byte

		if isVid {
			// Video: try bundled ffmpeg keyframe first (1.5s then 0s fallback, with yuvj420p for 10-bit HDR iPhone MOV!).
			if ff := findBundledFFmpeg(); ff != "" {
				streamSrc := rawURL
				if streamSrc == "" {
					streamSrc = proxyURL
				}
				outBytes = extractFrameViaFFmpeg(r.Context(), ff, streamSrc, olURL, olTok, width, true)
				if len(outBytes) < 128 && r.Context().Err() == nil {
					outBytes = extractFrameViaFFmpeg(r.Context(), ff, streamSrc, olURL, olTok, width, false)
				}
				if len(outBytes) < 128 && streamSrc != proxyURL && r.Context().Err() == nil {
					outBytes = extractFrameViaFFmpeg(r.Context(), ff, proxyURL, olURL, olTok, width, true)
					if len(outBytes) < 128 && r.Context().Err() == nil {
						outBytes = extractFrameViaFFmpeg(r.Context(), ff, proxyURL, olURL, olTok, width, false)
					}
				}
				// Crypt/short-video fallback: download compact video (<= 24 MiB) to a seekable local temp file!
				if len(outBytes) < 128 && r.Context().Err() == nil {
					for _, u := range uniqueNonEmpty(rawURL, proxyURL, buildOpenListDirectURL(olURL, remotePath, sign)) {
						if raw, ok := downloadPhotoBytes(r.Context(), u, olURL, olTok, 24<<20); ok && len(raw) > 256 {
							if jpg, _ := transcodeBytesViaFFmpeg(r.Context(), ff, raw, ext, width); len(jpg) > 128 {
								outBytes = jpg
								break
							}
						}
					}
				}
			}
			if len(outBytes) < 128 && freshThumb != "" {
				if raw, ok := downloadPhotoBytes(r.Context(), freshThumb, olURL, olTok, 8<<20); ok {
					if resized, _, _, ok2 := buildResizedJpegThumbnail(raw, width); ok2 {
						outBytes = resized
					} else if isLikelyBrowserImage(raw) {
						outBytes = raw
					}
				}
			}
		} else {
			// Photo:
			// Tier 1: Fresh OpenList CDN thumbnail (tiny & instant for Aliyun/Quark/115/Tianyi!)
			if freshThumb != "" {
				if raw, ok := downloadPhotoBytes(r.Context(), freshThumb, olURL, olTok, 10<<20); ok {
					if resized, _, _, ok2 := buildResizedJpegThumbnail(raw, width); ok2 {
						outBytes = resized
					} else if isLikelyBrowserImage(raw) {
						outBytes = raw
					}
				}
			}

			// Tier 2: Direct raw_url or /p/ OpenList proxy (works on Crypt encrypted drives, WebDAV, NAS!)
			// For Apple HEIC/HEIF/DNG: download ONCE to a seekable local temp file and decode with FFmpeg 8.1
			// (`format=yuvj420p` fixes 10-bit Apple HDR HEIC!) instead of unseekable pipe:0 or flaky HTTP 206 seeks!
			if len(outBytes) < 128 {
				ff := findBundledFFmpeg()
				candidates := uniqueNonEmpty(rawURL, proxyURL, buildOpenListDirectURL(olURL, remotePath, sign))
				for _, u := range candidates {
					if r.Context().Err() != nil {
						break
					}
					raw, ok := downloadPhotoBytes(r.Context(), u, olURL, olTok, 36<<20)
					if !ok || len(raw) < 64 {
						continue
					}
					if resized, _, _, ok2 := buildResizedJpegThumbnail(raw, width); ok2 {
						outBytes = resized
						break
					}
					if ff != "" {
						if jpg, ffErr := transcodeBytesViaFFmpeg(r.Context(), ff, raw, ext, width); len(jpg) > 128 {
							outBytes = jpg
							break
						} else if ffErr != "" {
							s.logDiag("WARN", "PhotosThumb", fmt.Sprintf("ffmpeg transcode err path=%s ext=%s: %s", remotePath, ext, ffErr))
						}
					}
					if isHeif {
						if emb, ok2 := extractEmbeddedExifJpeg(raw, width); ok2 && len(emb) > 128 {
							outBytes = emb
							break
						}
					}
					if isLikelyBrowserImage(raw) {
						outBytes = raw
						break
					}
				}
			}
		}

		if len(outBytes) < 64 {
			if r.Context().Err() != nil {
				return
			}
			s.logDiag("WARN", "PhotosThumb", fmt.Sprintf("thumb failed path=%s video=%v has_raw=%v has_thumb=%v", remotePath, isVid, rawURL != "", freshThumb != ""))
			http.Error(w, "thumbnail unavailable", http.StatusBadGateway)
			return
		}

		_ = os.MkdirAll(cacheDir, 0o755)
		tmp := cacheFile + "." + strconv.FormatInt(time.Now().UnixNano(), 36) + ".tmp"
		if os.WriteFile(tmp, outBytes, 0o644) == nil {
			_ = os.Rename(tmp, cacheFile)
		}

		w.Header().Set("Content-Type", detectPhotoContentType(outBytes, ext))
		w.Header().Set("Cache-Control", "public, max-age=604800, immutable")
		w.Header().Set("X-Glass-Thumb-Cache", "MISS")
		_, _ = w.Write(outBytes)
	})

	// 8. Full-Resolution Lightbox Image Proxy (`/v1/photos/full`)
	//    Automatically transcodes Apple HEIC/HEIF -> high-res JPEG on Windows/Android WebViews so iPhone photos NEVER show broken!
	s.mux.HandleFunc("/v1/photos/full", func(w http.ResponseWriter, r *http.Request) {
		if !s.photosImgAuthorized(r) {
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
		needJpeg := strings.EqualFold(q.Get("format"), "jpeg")

		olURL, olTok := s.resolveOpenListSession(siteID, "", "")
		olURL = strings.TrimRight(strings.TrimSpace(olURL), "/")
		if olURL == "" {
			http.Error(w, "no active openlist session", http.StatusServiceUnavailable)
			return
		}
		ext := fileExtLower(remotePath)
		rawURL, _, sign := s.fetchOpenListFileMeta(r.Context(), olURL, olTok, remotePath)
		proxyURL := buildOpenListProxyURL(olURL, remotePath, sign)

		// HEIC/HEIF/DNG full-res transcode cache for Windows WebView2 / Android Chromium compatibility
		if needJpeg && photosHeifExtSet[ext] {
			cacheDir := filepath.Join(s.Store.DataDir(), "photos-full-cache")
			sum := sha256.Sum256([]byte("heif2jpg-v2|" + siteID + "|" + remotePath))
			cacheFile := filepath.Join(cacheDir, hex.EncodeToString(sum[:])+".jpg")
			if data, err := os.ReadFile(cacheFile); err == nil && len(data) > 128 {
				w.Header().Set("Content-Type", "image/jpeg")
				w.Header().Set("Cache-Control", "public, max-age=86400")
				_, _ = w.Write(data)
				return
			}
			candidates := uniqueNonEmpty(rawURL, proxyURL, buildOpenListDirectURL(olURL, remotePath, sign))
			ff := findBundledFFmpeg()
			for _, u := range candidates {
				if r.Context().Err() != nil {
					return
				}
				var jpg []byte
				if raw, ok := downloadPhotoBytes(r.Context(), u, olURL, olTok, 48<<20); ok && len(raw) > 64 {
					if ff != "" {
						jpg, _ = transcodeBytesViaFFmpeg(r.Context(), ff, raw, ext, 2400)
					}
					if len(jpg) <= 128 {
						if resized, _, _, ok2 := buildResizedJpegThumbnail(raw, 2400); ok2 {
							jpg = resized
						}
					}
					if len(jpg) <= 128 {
						if emb, ok2 := extractEmbeddedExifJpeg(raw, 2400); ok2 {
							jpg = emb
						}
					}
				}
				if len(jpg) > 128 {
					_ = os.MkdirAll(cacheDir, 0o755)
					tmp := cacheFile + "." + strconv.FormatInt(time.Now().UnixNano(), 36) + ".tmp"
					if os.WriteFile(tmp, jpg, 0o644) == nil {
						_ = os.Rename(tmp, cacheFile)
					}
					w.Header().Set("Content-Type", "image/jpeg")
					w.Header().Set("Cache-Control", "public, max-age=86400")
					_, _ = w.Write(jpg)
					return
				}
			}
			if r.Context().Err() == nil {
				s.logDiag("WARN", "PhotosFull", fmt.Sprintf("heif2jpg transcode failed path=%s ext=%s has_ffmpeg=%v", remotePath, ext, ff != ""))
				http.Error(w, "HEIC image decode unavailable", http.StatusBadGateway)
			}
			return
		}

		// Stream directly without buffering 64MB in RAM (using timeout-free streaming HTTP client!)
		candidates := uniqueNonEmpty(rawURL, proxyURL, buildOpenListDirectURL(olURL, remotePath, sign))
		var lastStatus int
		var lastErr string
		for _, u := range candidates {
			if r.Context().Err() != nil {
				return
			}
			req, err := http.NewRequestWithContext(r.Context(), http.MethodGet, u, nil)
			if err != nil {
				lastErr = err.Error()
				continue
			}
			req.Header.Set("User-Agent", photosBrowserUA)
			if olTok != "" && strings.HasPrefix(u, olURL) {
				req.Header.Set("Authorization", olTok)
			}
			resp, err := photosStreamHTTP.Do(req)
			if err != nil {
				lastErr = err.Error()
				continue
			}
			lastStatus = resp.StatusCode
			if resp.StatusCode >= 200 && resp.StatusCode < 300 {
				defer resp.Body.Close()
				ct := resp.Header.Get("Content-Type")
				if ct == "" || ct == "application/octet-stream" {
					ct = extToImageMime(ext)
				}
				w.Header().Set("Content-Type", ct)
				w.Header().Set("Cache-Control", "public, max-age=3600")
				if cl := resp.Header.Get("Content-Length"); cl != "" {
					w.Header().Set("Content-Length", cl)
				}
				_, _ = io.Copy(w, resp.Body)
				return
			}
			resp.Body.Close()
		}
		if r.Context().Err() == nil {
			s.logDiag("WARN", "PhotosFull", fmt.Sprintf("full photo failed path=%s ext=%s status=%d err=%s", remotePath, ext, lastStatus, lastErr))
			http.Error(w, "full photo unavailable", http.StatusBadGateway)
		}
	})

	// 9. On-Demand 64 KiB HTTP Range EXIF & GPS Extractor (`/v1/photos/exif`)
	s.mux.HandleFunc("/v1/photos/exif", func(w http.ResponseWriter, r *http.Request) {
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

		cacheDir := filepath.Join(s.Store.DataDir(), "photos-exif-cache")
		sum := sha256.Sum256([]byte("exif|" + siteID + "|" + remotePath))
		cacheFile := filepath.Join(cacheDir, hex.EncodeToString(sum[:])+".json")
		if raw, err := os.ReadFile(cacheFile); err == nil && len(raw) > 2 {
			w.Header().Set("Cache-Control", "public, max-age=86400")
			_, _ = w.Write(raw)
			return
		}

		olURL, olTok := s.resolveOpenListSession(siteID, "", "")
		olURL = strings.TrimRight(strings.TrimSpace(olURL), "/")
		var info PhotoExifInfo
		if olURL != "" && !photosVideoExtSet[fileExtLower(remotePath)] {
			rawURL, _, sign := s.fetchOpenListFileMeta(r.Context(), olURL, olTok, remotePath)
			proxyURL := buildOpenListProxyURL(olURL, remotePath, sign)
			for _, u := range uniqueNonEmpty(rawURL, proxyURL) {
				req, err := http.NewRequestWithContext(r.Context(), http.MethodGet, u, nil)
				if err != nil {
					continue
				}
				req.Header.Set("User-Agent", photosBrowserUA)
				req.Header.Set("Range", "bytes=0-65535")
				if olTok != "" && strings.HasPrefix(u, olURL) {
					req.Header.Set("Authorization", olTok)
				}
				resp, err := photosDirectHTTP.Do(req)
				if err != nil {
					continue
				}
				if resp.StatusCode == http.StatusOK || resp.StatusCode == http.StatusPartialContent {
					hdr, _ := io.ReadAll(io.LimitReader(resp.Body, 65536))
					resp.Body.Close()
					info = parseJpegExifHeader(hdr)
					break
				}
				resp.Body.Close()
			}
		}

		out, _ := json.Marshal(info)
		if info.CameraSummary != "" || info.Width > 0 || info.TakenUnix > 0 || info.TakenAt != "" || info.GPSLatitude != nil {
			_ = os.MkdirAll(cacheDir, 0o755)
			_ = os.WriteFile(cacheFile, out, 0o644)
		}
		_, _ = w.Write(out)
	})
}

func acquirePhotoInflight(key string) (chan struct{}, bool) {
	photosInflightMu.Lock()
	defer photosInflightMu.Unlock()
	if ch, ok := photosInflight[key]; ok {
		return ch, false
	}
	ch := make(chan struct{})
	photosInflight[key] = ch
	return ch, true
}

func releasePhotoInflight(key string, ch chan struct{}) {
	photosInflightMu.Lock()
	if photosInflight[key] == ch {
		delete(photosInflight, key)
	}
	photosInflightMu.Unlock()
	close(ch)
}

func (s *Server) fetchOpenListFileMeta(ctx context.Context, olURL, olTok, remotePath string) (rawURL, thumb, sign string) {
	base := strings.TrimRight(strings.TrimSpace(olURL), "/")
	if base == "" {
		return "", "", ""
	}
	payload, _ := json.Marshal(map[string]any{"path": remotePath, "password": ""})
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, base+"/api/fs/get", bytes.NewReader(payload))
	if err != nil {
		return "", "", ""
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("User-Agent", photosBrowserUA)
	if olTok != "" {
		req.Header.Set("Authorization", olTok)
	}
	resp, err := photosDirectHTTP.Do(req)
	if err != nil {
		return "", "", ""
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 512*1024))
	var parsed struct {
		Code int `json:"code"`
		Data struct {
			RawURL string `json:"raw_url"`
			Thumb  string `json:"thumb"`
			Sign   string `json:"sign"`
		} `json:"data"`
	}
	if json.Unmarshal(body, &parsed) == nil && parsed.Code == 200 {
		return strings.TrimSpace(parsed.Data.RawURL), strings.TrimSpace(parsed.Data.Thumb), strings.TrimSpace(parsed.Data.Sign)
	}
	return "", "", ""
}

func buildOpenListProxyURL(olURL, remotePath, sign string) string {
	segs := strings.Split(strings.TrimPrefix(db.NormalizePath(remotePath), "/"), "/")
	for i, seg := range segs {
		segs[i] = url.PathEscape(seg)
	}
	u := strings.TrimRight(olURL, "/") + "/p/" + strings.Join(segs, "/") + "?force=1&d=1"
	if sign != "" {
		u += "&sign=" + url.QueryEscape(sign)
	}
	return u
}

func buildOpenListDirectURL(olURL, remotePath, sign string) string {
	segs := strings.Split(strings.TrimPrefix(db.NormalizePath(remotePath), "/"), "/")
	for i, seg := range segs {
		segs[i] = url.PathEscape(seg)
	}
	u := strings.TrimRight(olURL, "/") + "/d/" + strings.Join(segs, "/")
	if sign != "" {
		u += "?sign=" + url.QueryEscape(sign)
	}
	return u
}

func downloadPhotoBytes(ctx context.Context, targetURL, olURL, olTok string, maxBytes int64) ([]byte, bool) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, targetURL, nil)
	if err != nil {
		return nil, false
	}
	req.Header.Set("User-Agent", photosBrowserUA)
	if olTok != "" && strings.HasPrefix(targetURL, olURL) {
		req.Header.Set("Authorization", olTok)
	}
	resp, err := photosDirectHTTP.Do(req)
	if err != nil {
		return nil, false
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, false
	}
	if resp.ContentLength > maxBytes {
		return nil, false
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxBytes+1))
	if err != nil || int64(len(data)) > maxBytes || len(data) < 64 {
		return nil, false
	}
	return data, true
}

func findBundledFFmpeg() string {
	exeName := "ffmpeg"
	if runtime.GOOS == "windows" {
		exeName = "ffmpeg.exe"
	}
	if self, err := os.Executable(); err == nil {
		dir := filepath.Dir(self)
		candidates := []string{
			filepath.Join(dir, "Cinema", "ffmpeg", exeName),
			filepath.Join(dir, "..", "Cinema", "ffmpeg", exeName),
			filepath.Join(dir, "ffmpeg", exeName),
			filepath.Join(dir, exeName),
		}
		for _, c := range candidates {
			if st, err := os.Stat(c); err == nil && !st.IsDir() {
				return c
			}
		}
	}
	if p, err := exec.LookPath(exeName); err == nil {
		return p
	}
	return ""
}

func extractFrameViaFFmpeg(ctx context.Context, ffmpegPath, mediaURL, olURL, olTok string, maxWidth int, seek bool) []byte {
	select {
	case photosFfmpegSem <- struct{}{}:
		defer func() { <-photosFfmpegSem }()
	case <-ctx.Done():
		return nil
	}
	tctx, cancel := context.WithTimeout(ctx, 18*time.Second)
	defer cancel()

	args := []string{"-hide_banner", "-loglevel", "error", "-user_agent", photosBrowserUA}
	if olTok != "" && strings.HasPrefix(mediaURL, olURL) {
		args = append(args, "-headers", "Authorization: "+olTok+"\r\n")
	}
	if seek {
		args = append(args, "-ss", "1.5")
	}
	args = append(args,
		"-i", mediaURL,
		"-map", "0:v:0",
		"-frames:v", "1",
		"-vf", fmt.Sprintf("scale=%d:-2:force_original_aspect_ratio=decrease,format=yuvj420p", maxWidth),
		"-pix_fmt", "yuvj420p",
		"-strict", "-1",
		"-q:v", "4",
		"-f", "image2pipe",
		"-vcodec", "mjpeg",
		"pipe:1",
	)
	cmd := exec.CommandContext(tctx, ffmpegPath, args...)
	hideCmdWindow(cmd)
	var out bytes.Buffer
	cmd.Stdout = &out
	if err := cmd.Run(); err == nil && out.Len() > 128 {
		return out.Bytes()
	}
	return nil
}

// transcodeBytesViaFFmpeg writes media bytes to a seekable local temp file (critical for ISO BMFF HEIC/HEIF
// tiled grids & MP4/MOV moov/meta boxes which CANNOT be decoded from unseekable pipe:0!) and converts to
// full-range 8-bit JPEG (`format=yuvj420p` fixes 10-bit Apple HDR HEIC & Dolby Vision MOV!).
func transcodeBytesViaFFmpeg(ctx context.Context, ffmpegPath string, raw []byte, ext string, maxWidth int) ([]byte, string) {
	select {
	case photosFfmpegSem <- struct{}{}:
		defer func() { <-photosFfmpegSem }()
	case <-ctx.Done():
		return nil, "context canceled"
	}

	safeExt := strings.ToLower(strings.TrimPrefix(strings.TrimSpace(ext), "."))
	if safeExt == "" || len(safeExt) > 8 {
		safeExt = "bin"
	}
	tmpFile, err := os.CreateTemp("", "glass-media-*."+safeExt)
	if err != nil {
		return nil, err.Error()
	}
	tmpPath := tmpFile.Name()
	defer os.Remove(tmpPath)
	if _, err := tmpFile.Write(raw); err != nil {
		_ = tmpFile.Close()
		return nil, err.Error()
	}
	if err := tmpFile.Close(); err != nil {
		return nil, err.Error()
	}

	qVal := "4"
	if maxWidth >= 1600 {
		qVal = "2"
	}
	vf := fmt.Sprintf("scale=%d:-2:force_original_aspect_ratio=decrease,format=yuvj420p", maxWidth)
	var lastErr string

	runPass := func(mapArg []string) []byte {
		tctx, cancel := context.WithTimeout(ctx, 16*time.Second)
		defer cancel()
		args := []string{"-hide_banner", "-loglevel", "error", "-i", tmpPath}
		args = append(args, mapArg...)
		args = append(args,
			"-frames:v", "1",
			"-vf", vf,
			"-pix_fmt", "yuvj420p",
			"-strict", "-1",
			"-q:v", qVal,
			"-f", "image2pipe",
			"-vcodec", "mjpeg",
			"pipe:1",
		)
		cmd := exec.CommandContext(tctx, ffmpegPath, args...)
		hideCmdWindow(cmd)
		var out, errBuf bytes.Buffer
		cmd.Stdout = &out
		cmd.Stderr = &errBuf
		if err := cmd.Run(); err == nil && out.Len() > 128 {
			return out.Bytes()
		}
		if s := strings.TrimSpace(errBuf.String()); s != "" {
			if len(s) > 220 {
				s = s[:220]
			}
			lastErr = s
		}
		return nil
	}

	// IMPORTANT for FFmpeg 7+/8+ Apple HEIC tiled grids: default stream selection (NO `-map`)
	// automatically uses the stitched HEIF tile-grid primary stream group instead of a single 512x512 sub-tile!
	if photosHeifExtSet[safeExt] {
		if jpg := runPass(nil); len(jpg) > 128 {
			return jpg, ""
		}
		if jpg := runPass([]string{"-map", "0:v:0"}); len(jpg) > 128 {
			return jpg, ""
		}
		return nil, lastErr
	}

	if jpg := runPass([]string{"-map", "0:v:0"}); len(jpg) > 128 {
		return jpg, ""
	}
	if jpg := runPass(nil); len(jpg) > 128 {
		return jpg, ""
	}
	return nil, lastErr
}

// isLikelyBrowserImage ONLY returns true for formats natively renderable by Chromium WebView2 / Android WebView / WKWebView
// (JPEG, PNG, WebP, GIF, BMP, AVIF). Raw HEIC/HEIF (`ftypheic`/`ftypmif1`) returns FALSE so it is NEVER cached
// raw into photos-thumb-cache where Windows/Android Chromium would render a broken image!
func isLikelyBrowserImage(data []byte) bool {
	ct := http.DetectContentType(data)
	if strings.HasPrefix(ct, "image/") {
		return true
	}
	// Only AVIF (not HEIC/HEIF!) is universally supported in modern Chromium & Safari <img>
	if len(data) >= 12 && string(data[4:8]) == "ftyp" {
		brand := string(data[8:12])
		if brand == "avif" || brand == "avis" {
			return true
		}
	}
	return false
}

func detectPhotoContentType(data []byte, ext string) string {
	ct := http.DetectContentType(data)
	if strings.HasPrefix(ct, "image/") {
		return ct
	}
	return extToImageMime(ext)
}

func extToImageMime(ext string) string {
	switch strings.ToLower(ext) {
	case "jpg", "jpeg":
		return "image/jpeg"
	case "png":
		return "image/png"
	case "webp":
		return "image/webp"
	case "gif":
		return "image/gif"
	case "avif":
		return "image/avif"
	case "heic", "heif":
		return "image/heic"
	default:
		return "application/octet-stream"
	}
}

func uniqueNonEmpty(vals ...string) []string {
	seen := map[string]bool{}
	var out []string
	for _, v := range vals {
		v = strings.TrimSpace(v)
		if v != "" && !seen[v] {
			seen[v] = true
			out = append(out, v)
		}
	}
	return out
}

func (s *Server) photoThumbCacheStats() (int, int64) {
	cacheDir := filepath.Join(s.Store.DataDir(), "photos-thumb-cache")
	entries, err := os.ReadDir(cacheDir)
	if err != nil {
		return 0, 0
	}
	count := 0
	var total int64
	for _, e := range entries {
		if e.IsDir() || strings.HasSuffix(e.Name(), ".tmp") {
			continue
		}
		if info, err := e.Info(); err == nil {
			count++
			total += info.Size()
		}
	}
	return count, total
}
