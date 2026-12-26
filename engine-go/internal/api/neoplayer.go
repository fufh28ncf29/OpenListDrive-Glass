package api

import (
	"encoding/json"
	"io"
	"net/http"
	"path"
	"sort"
	"strconv"
	"strings"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/lyrics"
	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/neoplayer"
	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/renamer"
)

type musicAlbumGroup struct {
	Name       string   `json:"name"`
	Artist     string   `json:"artist"`
	CoverRef   string   `json:"cover_ref,omitempty"`
	TrackCount int      `json:"track_count"`
	Tracks     []string `json:"tracks"`
}

type musicArtistGroup struct {
	Name       string   `json:"name"`
	AlbumCount int      `json:"album_count"`
	TrackCount int      `json:"track_count"`
	Tracks     []string `json:"tracks"`
}

func (s *Server) registerNeoPlayer() {
	// 1. NeoPlayer MediaInfo technical badge extraction (4K / DV / HDR10 / HEVC / Atmos / REMUX)
	s.mux.HandleFunc("/v1/cinema/mediainfo", func(w http.ResponseWriter, r *http.Request) {
		fn := strings.TrimSpace(r.URL.Query().Get("filename"))
		badges := neoplayer.ExtractMediaBadges(fn)
		_ = json.NewEncoder(w).Encode(badges)
	})

	// 2. NeoPlayer Wyzie online subtitle search (`https://sub.wyzie.io`)
	s.mux.HandleFunc("/v1/cinema/subtitles/search", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		season, _ := strconv.Atoi(q.Get("season"))
		episode, _ := strconv.Atoi(q.Get("episode"))
		lang := strings.TrimSpace(q.Get("lang"))
		if lang == "" {
			lang = "zh"
		}
		subs, err := neoplayer.SearchWyzieSubtitles(
			r.Context(), bookHTTP,
			q.Get("tmdb_id"), q.Get("query"), season, episode, lang, q.Get("key"),
		)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"subtitles": subs, "count": len(subs)})
	})

	// 3. Download online subtitle & write directly next to the video on OpenList cloud drive!
	s.mux.HandleFunc("/v1/cinema/subtitles/download-to-cloud", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		var req struct {
			SiteID          string `json:"site_id"`
			SubtitleURL     string `json:"subtitle_url"`
			VideoRemotePath string `json:"video_remote_path"`
			Lang            string `json:"lang"`
			Format          string `json:"format"`
			OpenListURL     string `json:"openlist_url"`
			OpenListToken   string `json:"openlist_token"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 128*1024)).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		subReq, err := http.NewRequestWithContext(r.Context(), http.MethodGet, strings.TrimSpace(req.SubtitleURL), nil)
		if err != nil || !bookURL(subReq.URL) {
			http.Error(w, "invalid subtitle url", http.StatusBadRequest)
			return
		}
		subReq.Header.Set("User-Agent", "OpenListDrive-Glass/1.0")
		resp, err := bookHTTP.Do(subReq)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		defer resp.Body.Close()
		if resp.StatusCode < 200 || resp.StatusCode >= 300 {
			http.Error(w, "subtitle download failed", http.StatusBadGateway)
			return
		}
		data, err := io.ReadAll(http.MaxBytesReader(w, resp.Body, 2<<20))
		if err != nil || len(data) == 0 {
			http.Error(w, "empty or oversized subtitle", http.StatusBadGateway)
			return
		}
		sidecarPath := neoplayer.BuildSidecarSubtitlePath(req.VideoRemotePath, req.Lang, req.Format)
		olURL, olTok := s.resolveOpenListSession(req.SiteID, req.OpenListURL, req.OpenListToken)
		ol := renamer.NewOpenListClient(olURL, olTok)
		if err := ol.WriteFile(r.Context(), sidecarPath, data); err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":         true,
			"saved_path": sidecarPath,
			"bytes":      len(data),
		})
	})

	// 4. NeoPlayer DandanPlay (弹弹play) danmaku episode search & comments
	s.mux.HandleFunc("/v1/cinema/danmaku/search", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		eps, err := neoplayer.SearchDandanEpisodes(
			r.Context(), bookHTTP,
			q.Get("base_url"), q.Get("app_id"), q.Get("app_secret"),
			q.Get("anime"), q.Get("episode"),
		)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"episodes": eps, "count": len(eps)})
	})

	s.mux.HandleFunc("/v1/cinema/danmaku/comments", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		epID, err := strconv.ParseInt(strings.TrimSpace(q.Get("episode_id")), 10, 64)
		if err != nil || epID <= 0 {
			http.Error(w, "invalid episode_id", http.StatusBadRequest)
			return
		}
		comments, err := neoplayer.FetchDandanComments(
			r.Context(), bookHTTP,
			q.Get("base_url"), q.Get("app_id"), q.Get("app_secret"), epID,
		)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"comments": comments, "count": len(comments)})
	})

	// 5. NeoPlayer Skip Intro / Outro per-folder or per-series config
	s.mux.HandleFunc("/v1/cinema/skip-config", func(w http.ResponseWriter, r *http.Request) {
		switch r.Method {
		case http.MethodGet:
			key := strings.TrimSpace(r.URL.Query().Get("scope_key"))
			if key != "" {
				cfg, err := s.Store.GetSkipConfig(r.Context(), key)
				if err != nil {
					http.Error(w, err.Error(), http.StatusInternalServerError)
					return
				}
				if cfg == nil {
					cfg = &db.SkipConfigRow{ScopeKey: db.NormalizePath(key)}
				}
				_ = json.NewEncoder(w).Encode(map[string]any{"config": cfg})
				return
			}
			list, err := s.Store.ListSkipConfigs(r.Context())
			if err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"configs": list})
		case http.MethodPost:
			var cfg db.SkipConfigRow
			if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64*1024)).Decode(&cfg); err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			if err := s.Store.UpsertSkipConfig(r.Context(), cfg); err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "config": cfg})
		default:
			w.WriteHeader(http.StatusMethodNotAllowed)
		}
	})

	// 6. Unified Favorites across Cinema / Music / Books / Photos (syncs via .glass/ outbox!)
	s.mux.HandleFunc("/v1/favorites", func(w http.ResponseWriter, r *http.Request) {
		switch r.Method {
		case http.MethodGet:
			list, err := s.Store.ListFavorites(r.Context(), r.URL.Query().Get("site_id"), r.URL.Query().Get("kind"))
			if err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"favorites": list, "count": len(list)})
		case http.MethodPost:
			var fav db.FavoriteRow
			if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64*1024)).Decode(&fav); err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			if err := s.Store.SetFavorite(r.Context(), fav); err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			raw, _ := json.Marshal(fav)
			_, _ = s.Store.AppendSyncOutbox(r.Context(), db.SyncOutboxRow{
				EntityType: "favorite", EntityKey: fav.SiteID + "|" + db.NormalizePath(fav.RemotePath),
				Payload: string(raw), Deleted: fav.Deleted, DeviceID: s.syncConfig().DeviceID,
			})
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "favorite": fav})
		case http.MethodDelete:
			fav := db.FavoriteRow{
				SiteID:     r.URL.Query().Get("site_id"),
				RemotePath: r.URL.Query().Get("remote_path"),
				Kind:       r.URL.Query().Get("kind"),
				Deleted:    true,
			}
			if err := s.Store.SetFavorite(r.Context(), fav); err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			raw, _ := json.Marshal(fav)
			_, _ = s.Store.AppendSyncOutbox(r.Context(), db.SyncOutboxRow{
				EntityType: "favorite", EntityKey: fav.SiteID + "|" + db.NormalizePath(fav.RemotePath),
				Payload: string(raw), Deleted: true, DeviceID: s.syncConfig().DeviceID,
			})
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
		default:
			w.WriteHeader(http.StatusMethodNotAllowed)
		}
	})

	// 7. Unified Playlists (video & music playlists — NeoPlayer + OuterTune/Navidrome)
	s.mux.HandleFunc("/v1/playlists", func(w http.ResponseWriter, r *http.Request) {
		switch r.Method {
		case http.MethodGet:
			list, err := s.Store.ListPlaylists(r.Context(), r.URL.Query().Get("site_id"), r.URL.Query().Get("kind"))
			if err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"playlists": list, "count": len(list)})
		case http.MethodPost:
			var pl db.PlaylistRow
			if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&pl); err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			if err := s.Store.UpsertPlaylist(r.Context(), pl); err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			raw, _ := json.Marshal(pl)
			_, _ = s.Store.AppendSyncOutbox(r.Context(), db.SyncOutboxRow{
				EntityType: "playlist", EntityKey: pl.PlaylistID,
				Payload: string(raw), Deleted: pl.Deleted, DeviceID: s.syncConfig().DeviceID,
			})
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "playlist": pl})
		case http.MethodDelete:
			id := strings.TrimSpace(r.URL.Query().Get("playlist_id"))
			if err := s.Store.DeletePlaylist(r.Context(), id); err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			raw, _ := json.Marshal(db.PlaylistRow{PlaylistID: id, Deleted: true})
			_, _ = s.Store.AppendSyncOutbox(r.Context(), db.SyncOutboxRow{
				EntityType: "playlist", EntityKey: id, Payload: string(raw), Deleted: true, DeviceID: s.syncConfig().DeviceID,
			})
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
		default:
			w.WriteHeader(http.StatusMethodNotAllowed)
		}
	})

	// 8. P1 OuterTune / Amperfy / Navidrome Music Smart Grouping (Albums, Artists, Favorites, Playlists)
	s.mux.HandleFunc("/v1/music/library", func(w http.ResponseWriter, r *http.Request) {
		siteID := r.URL.Query().Get("site_id")
		prefix := r.URL.Query().Get("prefix")
		audioExts := []string{"mp3", "flac", "wav", "aac", "m4a", "ogg", "opus", "wma", "aiff", "alac"}

		tags, _ := s.Store.ListAssetTags(r.Context(), siteID, "music")
		favs, _ := s.Store.ListFavorites(r.Context(), siteID, "music")
		pls, _ := s.Store.ListPlaylists(r.Context(), siteID, "music")

		albumMap := map[string]*musicAlbumGroup{}
		artistMap := map[string]*musicArtistGroup{}
		artistAlbums := map[string]map[string]struct{}{}
		totalTracks := 0
		cursor := ""
		for {
			page, err := s.Store.QueryIndexedPaged(r.Context(), siteID, prefix, audioExts, cursor, 1000)
			if err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			for _, f := range page.Items {
				totalTracks++
				tag := tags[f.RemotePath]
				artist := strings.TrimSpace(tag.Artist)
				album := strings.TrimSpace(tag.Album)
				if artist == "" {
					artist, _ = lyrics.GuessArtistAndTitle(f.Name)
				}
				if artist == "" {
					artist = "未知歌手"
				}
				if album == "" {
					parent := path.Base(path.Dir(f.RemotePath))
					if parent != "" && parent != "." && parent != "/" {
						album = parent
					} else {
						album = "未分类专辑"
					}
				}
				albKey := strings.ToLower(album + "|" + artist)
				ag := albumMap[albKey]
				if ag == nil {
					ag = &musicAlbumGroup{Name: album, Artist: artist, CoverRef: tag.CoverRef}
					albumMap[albKey] = ag
				} else if ag.CoverRef == "" && tag.CoverRef != "" {
					ag.CoverRef = tag.CoverRef
				}
				ag.TrackCount++
				ag.Tracks = append(ag.Tracks, f.RemotePath)

				artKey := strings.ToLower(artist)
				rg := artistMap[artKey]
				if rg == nil {
					rg = &musicArtistGroup{Name: artist}
					artistMap[artKey] = rg
					artistAlbums[artKey] = map[string]struct{}{}
				}
				rg.TrackCount++
				rg.Tracks = append(rg.Tracks, f.RemotePath)
				artistAlbums[artKey][albKey] = struct{}{}
			}
			if !page.HasMore || page.NextCursor == "" {
				break
			}
			cursor = page.NextCursor
		}

		albums := make([]musicAlbumGroup, 0, len(albumMap))
		for _, ag := range albumMap {
			albums = append(albums, *ag)
		}
		sort.Slice(albums, func(i, j int) bool {
			if albums[i].TrackCount != albums[j].TrackCount {
				return albums[i].TrackCount > albums[j].TrackCount
			}
			return strings.ToLower(albums[i].Name) < strings.ToLower(albums[j].Name)
		})

		artists := make([]musicArtistGroup, 0, len(artistMap))
		for k, rg := range artistMap {
			rg.AlbumCount = len(artistAlbums[k])
			artists = append(artists, *rg)
		}
		sort.Slice(artists, func(i, j int) bool {
			if artists[i].TrackCount != artists[j].TrackCount {
				return artists[i].TrackCount > artists[j].TrackCount
			}
			return strings.ToLower(artists[i].Name) < strings.ToLower(artists[j].Name)
		})

		_ = json.NewEncoder(w).Encode(map[string]any{
			"total_tracks": totalTracks,
			"albums":       albums,
			"artists":      artists,
			"favorites":    favs,
			"playlists":    pls,
		})
	})
}
