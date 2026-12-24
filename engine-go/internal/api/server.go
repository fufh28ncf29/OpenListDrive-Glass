package api

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"net"
	"net/http"
	"strconv"
	"strings"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/lyrics"
	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/scraper"
)

// Server exposes the unified loopback REST API consumed by all 4 native shells
// (WinUI 3, SwiftUI macOS, SwiftUI iOS/LiveContainer, Jetpack Compose Android).
type Server struct {
	Store   *db.Store
	Lyrics  *lyrics.Aggregator
	Scraper *scraper.Scraper
	Token   string
	mux     *http.ServeMux
	ln      net.Listener
	httpSrv *http.Server
}

func New(store *db.Store, token string) *Server {
	if token == "" {
		b := make([]byte, 16)
		_, _ = rand.Read(b)
		token = hex.EncodeToString(b)
	}
	s := &Server{
		Store:   store,
		Lyrics:  lyrics.NewAggregator(),
		Scraper: scraper.New(scraper.Config{}),
		Token:   token,
		mux:     http.NewServeMux(),
	}
	s.registerRoutes()
	return s
}

func (s *Server) Start(port int) (int, error) {
	ln, err := net.Listen("tcp", "127.0.0.1:"+strconv.Itoa(port))
	if err != nil {
		return 0, err
	}
	s.ln = ln
	s.httpSrv = &http.Server{Handler: s.authMiddleware(s.mux)}
	go func() { _ = s.httpSrv.Serve(ln) }()
	return ln.Addr().(*net.TCPAddr).Port, nil
}

func (s *Server) Close() error {
	if s.httpSrv != nil {
		return s.httpSrv.Close()
	}
	return nil
}

func (s *Server) authMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		if r.URL.Path == "/v1/health" {
			next.ServeHTTP(w, r)
			return
		}
		if s.Token != "" {
			got := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
			if got != s.Token {
				w.WriteHeader(http.StatusUnauthorized)
				_ = json.NewEncoder(w).Encode(map[string]string{"error": "unauthorized"})
				return
			}
		}
		next.ServeHTTP(w, r)
	})
}

func (s *Server) registerRoutes() {
	s.mux.HandleFunc("/v1/health", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"status":  "ok",
			"engine":  "openlistdrive-glass-engine-go",
			"version": "1.0.0-poc",
		})
	})

	s.mux.HandleFunc("/v1/index/upsert", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			Files []db.IndexedFile `json:"files"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		if err := s.Store.UpsertIndexedFiles(r.Context(), req.Files); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "upserted": len(req.Files)})
	})

	s.mux.HandleFunc("/v1/cinema/items", func(w http.ResponseWriter, r *http.Request) {
		siteID := r.URL.Query().Get("site_id")
		videoExts := []string{"mp4", "mkv", "mov", "avi", "m4v", "webm", "ts", "m2ts", "flv", "wmv"}
		files, err := s.Store.QueryIndexedByExtensions(r.Context(), siteID, "/", videoExts, 3000)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		enrichments, _ := s.Store.ListEnrichments(r.Context(), siteID)
		progress, _ := s.Store.ListRecentProgress(r.Context(), siteID, "video", 200)
		scopes, _ := s.Store.ListScopes(r.Context(), siteID, "")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"files":       files,
			"enrichments": enrichments,
			"progress":    progress,
			"scopes":      scopes,
		})
	})

	s.mux.HandleFunc("/v1/music/items", func(w http.ResponseWriter, r *http.Request) {
		siteID := r.URL.Query().Get("site_id")
		audioExts := []string{"mp3", "flac", "wav", "aac", "m4a", "ogg", "opus", "wma", "aiff", "alac"}
		files, err := s.Store.QueryIndexedByExtensions(r.Context(), siteID, "/", audioExts, 5000)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		tags, _ := s.Store.ListAssetTags(r.Context(), siteID, "music")
		_ = json.NewEncoder(w).Encode(map[string]any{"files": files, "tags": tags})
	})

	s.mux.HandleFunc("/v1/music/tags", func(w http.ResponseWriter, r *http.Request) {
		var tag db.AssetTag
		if err := json.NewDecoder(r.Body).Decode(&tag); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		if tag.Kind == "" {
			tag.Kind = "music"
		}
		if err := s.Store.UpsertAssetTag(r.Context(), tag); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
	})

	s.mux.HandleFunc("/v1/books/items", func(w http.ResponseWriter, r *http.Request) {
		siteID := r.URL.Query().Get("site_id")
		bookExts := []string{"epub", "mobi", "azw3", "azw", "kf8", "fb2", "pdf", "txt", "md", "markdown", "cbz", "cbr"}
		files, err := s.Store.QueryIndexedByExtensions(r.Context(), siteID, "/", bookExts, 5000)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		progress, _ := s.Store.ListRecentProgress(r.Context(), siteID, "book", 500)
		_ = json.NewEncoder(w).Encode(map[string]any{"files": files, "progress": progress})
	})

	s.mux.HandleFunc("/v1/index/query", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		siteID := q.Get("site_id")
		prefix := q.Get("prefix")
		var exts []string
		if raw := strings.TrimSpace(q.Get("exts")); raw != "" {
			exts = strings.Split(raw, ",")
		}
		limit, _ := strconv.Atoi(q.Get("limit"))
		items, err := s.Store.QueryIndexedByExtensions(r.Context(), siteID, prefix, exts, limit)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"items": items, "count": len(items)})
	})

	s.mux.HandleFunc("/v1/scopes", func(w http.ResponseWriter, r *http.Request) {
		switch r.Method {
		case http.MethodGet:
			list, err := s.Store.ListScopes(r.Context(), r.URL.Query().Get("site_id"), r.URL.Query().Get("kind"))
			if err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"scopes": list})
		case http.MethodPost:
			var sc db.LibraryScope
			if err := json.NewDecoder(r.Body).Decode(&sc); err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			if err := s.Store.UpsertScope(r.Context(), sc); err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
		case http.MethodDelete:
			id := r.URL.Query().Get("scope_id")
			if err := s.Store.DeleteScope(r.Context(), id); err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
		}
	})

	s.mux.HandleFunc("/v1/cinema/scrape", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			SiteID     string         `json:"site_id"`
			RemotePath string         `json:"remote_path"`
			FileName   string         `json:"file_name"`
			Kind       string         `json:"kind"`
			Config     scraper.Config `json:"config"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		sc := scraper.New(req.Config)
		enr := sc.ScrapeOne(r.Context(), req.SiteID, req.RemotePath, req.FileName, req.Kind)
		if err := s.Store.UpsertEnrichment(r.Context(), *enr); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"enrichment": enr,
			"nfo_xml":    scraper.BuildKodiNFO(*enr),
		})
	})

	s.mux.HandleFunc("/v1/music/lyrics", func(w http.ResponseWriter, r *http.Request) {
		artist := r.URL.Query().Get("artist")
		title := r.URL.Query().Get("title")
		if title == "" {
			artist, title = lyrics.GuessArtistAndTitle(r.URL.Query().Get("filename"))
		}
		enableNetEase := r.URL.Query().Get("netease") != "0"
		res := s.Lyrics.FetchOnline(r.Context(), artist, title, enableNetEase)
		_ = json.NewEncoder(w).Encode(res)
	})

	s.mux.HandleFunc("/v1/progress", func(w http.ResponseWriter, r *http.Request) {
		switch r.Method {
		case http.MethodGet:
			p, err := s.Store.GetProgress(r.Context(), r.URL.Query().Get("site_id"), r.URL.Query().Get("remote_path"))
			if err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"progress": p})
		case http.MethodPost:
			var p db.PlaybackProgress
			if err := json.NewDecoder(r.Body).Decode(&p); err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			if err := s.Store.UpsertProgress(r.Context(), p); err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
		}
	})

	s.mux.HandleFunc("/v1/books/highlights", func(w http.ResponseWriter, r *http.Request) {
		switch r.Method {
		case http.MethodGet:
			list, err := s.Store.ListHighlights(r.Context(), r.URL.Query().Get("site_id"), r.URL.Query().Get("remote_path"))
			if err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"highlights": list})
		case http.MethodPost:
			var h db.BookHighlight
			if err := json.NewDecoder(r.Body).Decode(&h); err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			if err := s.Store.UpsertHighlight(r.Context(), h); err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
		case http.MethodDelete:
			if err := s.Store.DeleteHighlight(r.Context(), r.URL.Query().Get("id")); err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
		}
	})
}
