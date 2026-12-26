package api

import (
	"archive/zip"
	"bytes"
	"crypto/sha256"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"encoding/xml"
	"fmt"
	"io"
	"net/http"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/renamer"
)

//go:embed books_ui.html
var booksHubPage []byte

var (
	booksHubExts   = []string{"epub", "mobi", "azw3", "azw", "kf8", "fb2", "pdf", "txt", "md", "markdown", "cbz", "cbr"}
	booksHubExtSet = map[string]bool{
		"epub": true, "mobi": true, "azw3": true, "azw": true, "kf8": true,
		"fb2": true, "pdf": true, "txt": true, "md": true, "markdown": true,
		"cbz": true, "cbr": true,
	}

	bookCoverSem      = make(chan struct{}, 6)
	bookCoverInflight = map[string]chan struct{}{}
	bookCoverMu       sync.Mutex
)

func isBooksScopeKind(kind string) bool {
	k := strings.ToLower(strings.TrimSpace(kind))
	return k == "books" || k == "book" || k == "reading"
}

func classifyBookKind(ext string) string {
	switch strings.ToLower(strings.TrimPrefix(ext, ".")) {
	case "pdf":
		return "pdf"
	case "cbz", "cbr":
		return "comic"
	case "txt", "md", "markdown":
		return "text"
	default:
		return "ebook"
	}
}

func guessBookTitleAndAuthor(fileName string) (title, author string) {
	stem := strings.TrimSuffix(path.Base(fileName), path.Ext(fileName))
	stem = strings.TrimSpace(stem)
	if stem == "" {
		return "未命名图书", ""
	}
	// Pattern: "书名 - 作者" or "《书名》作者"
	if strings.HasPrefix(stem, "《") {
		if idx := strings.Index(stem, "》"); idx > len("《") {
			t := strings.TrimSpace(stem[len("《"):idx])
			a := strings.TrimSpace(strings.TrimLeft(stem[idx+len("》"):], " -—·_作者：:"))
			if t != "" {
				return t, a
			}
		}
	}
	if parts := strings.SplitN(stem, " - ", 2); len(parts) == 2 {
		p0 := strings.TrimSpace(parts[0])
		p1 := strings.TrimSpace(parts[1])
		if p0 != "" && p1 != "" {
			return p0, p1
		}
	}
	return stem, ""
}

type BookFeedItem struct {
	ID              string  `json:"id"`
	SiteID          string  `json:"site_id"`
	RemotePath      string  `json:"remote_path"`
	DirPath         string  `json:"dir_path"`
	Name            string  `json:"name"`
	Title           string  `json:"title"`
	Author          string  `json:"author"`
	Ext             string  `json:"ext"`
	FormatBadge     string  `json:"format_badge"`
	Kind            string  `json:"kind"` // ebook | pdf | comic | text
	Size            int64   `json:"size"`
	Modified        int64   `json:"modified"`
	Sign            string  `json:"sign,omitempty"`
	ProgressPercent float64 `json:"progress_percent"`
	SavedCfi        string  `json:"saved_cfi,omitempty"`
	LastReadAt      float64 `json:"last_read_at,omitempty"`
	IsFavorite      bool    `json:"is_favorite"`
	CoverStyle      int     `json:"cover_style"`
}

func (s *Server) registerBooksHub() {
	// 1. Unified Legado-iOS × Apple Books Liquid Glass Books Hub SPA
	s.mux.HandleFunc("/v1/books-ui", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Header().Set("Referrer-Policy", "no-referrer")
		w.Header().Set("Cache-Control", "no-store")
		_, _ = w.Write(booksHubPage)
	})

	// 2. Native Client Bootstrap (absorbs OpenList session, existing book scopes & indexed files)
	s.mux.HandleFunc("/v1/books/bootstrap", func(w http.ResponseWriter, r *http.Request) {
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
			if isBooksScopeKind(es.Kind) {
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
			sc.Kind = "books"
			if strings.TrimSpace(sc.ScopeID) == "" {
				sum := sha256.Sum256([]byte("books|" + req.SiteID + "|" + strings.ToLower(normRoot)))
				sc.ScopeID = "books_" + hex.EncodeToString(sum[:8])
			}
			if strings.TrimSpace(sc.Label) == "" {
				base := path.Base(normRoot)
				if base == "/" || base == "." || base == "" {
					base = "云端书库"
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

		s.logDiag("INFO", "Books", fmt.Sprintf("Bootstrap site=%s scopes_added=%d files_imported=%d", req.SiteID, scopesSaved, filesSaved))
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":             true,
			"site_id":        req.SiteID,
			"scopes_added":   scopesSaved,
			"files_imported": filesSaved,
		})
	})

	// 3. Live OpenList Directory Picker for Books (`/v1/books/openlist/ls`)
	s.mux.HandleFunc("/v1/books/openlist/ls", func(w http.ResponseWriter, r *http.Request) {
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
		bookCount := 0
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
			} else if booksHubExtSet[fileExtLower(e.Name)] {
				bookCount++
			}
		}
		sort.Slice(dirs, func(i, j int) bool { return strings.ToLower(dirs[i].Name) < strings.ToLower(dirs[j].Name) })
		_ = json.NewEncoder(w).Encode(map[string]any{
			"dir_path":   dir,
			"dirs":       dirs,
			"book_count": bookCount,
		})
	})

	// 4. Add / Refresh / Delete Explicit Book Scope (NEVER scans entire cloud drive!)
	s.mux.HandleFunc("/v1/books/sync-scope", func(w http.ResponseWriter, r *http.Request) {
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
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "deleted": req.ScopeID})
			return
		}

		normRoot := db.NormalizePath(req.RootPath)
		scopeID := strings.TrimSpace(req.ScopeID)
		if scopeID == "" {
			sum := sha256.Sum256([]byte("books|" + req.SiteID + "|" + strings.ToLower(normRoot)))
			scopeID = "books_" + hex.EncodeToString(sum[:8])
		}
		label := strings.TrimSpace(req.Label)
		if label == "" {
			base := path.Base(normRoot)
			if base == "/" || base == "." || base == "" {
				base = "云端书库"
			}
			label = base
		}
		if err := s.localLibrary().UpsertScope(ctx, db.LibraryScope{
			ScopeID:  scopeID,
			SiteID:   req.SiteID,
			RootPath: normRoot,
			Kind:     "books",
			Label:    label,
		}); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}

		olURL, olTok := s.resolveOpenListSession(req.SiteID, req.OpenListURL, req.OpenListToken)
		olURL = strings.TrimRight(strings.TrimSpace(olURL), "/")
		scannedDirs := 0
		discovered := 0
		if olURL != "" {
			olClient := renamer.NewOpenListClient(olURL, olTok)
			olClient.HTTP = photosDirectHTTP
			queue := []string{normRoot}
			visited := map[string]bool{strings.ToLower(normRoot): true}
			var batch []db.IndexedFile
			const maxDirsPerSync = 200

			for len(queue) > 0 && scannedDirs < maxDirsPerSync {
				dir := queue[0]
				queue = queue[1:]
				scannedDirs++
				entries, err := olClient.ListDir(ctx, dir)
				if err != nil {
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
					if !booksHubExtSet[ext] && !musicCoverExtSet[ext] {
						continue
					}
					if booksHubExtSet[ext] {
						discovered++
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

		s.logDiag("INFO", "Books", fmt.Sprintf("Synced scope=%s root=%s dirs=%d books=%d", scopeID, normRoot, scannedDirs, discovered))
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":           true,
			"scope_id":     scopeID,
			"root_path":    normRoot,
			"scanned_dirs": scannedDirs,
			"discovered":   discovered,
		})
	})

	// 5. Unified Bookshelf Feed (Cloud Books + Progress + Highlights + Legado 3.0 Book Sources & Web Shelf)
	s.mux.HandleFunc("/v1/books/feed", func(w http.ResponseWriter, r *http.Request) {
		ctx := r.Context()
		siteID := strings.TrimSpace(r.URL.Query().Get("site_id"))
		if siteID == "" {
			siteID = "local-openlist"
		}

		allScopes, _ := s.Store.ListScopes(ctx, siteID, "")
		bookScopes := make([]db.LibraryScope, 0)
		for _, sc := range allScopes {
			if isBooksScopeKind(sc.Kind) {
				bookScopes = append(bookScopes, sc)
			}
		}

		progRows, _ := s.Store.ListRecentProgress(ctx, siteID, "book", 500)
		progByPath := make(map[string]db.PlaybackProgress, len(progRows))
		for _, pr := range progRows {
			progByPath[db.NormalizePath(pr.RemotePath)] = pr
		}

		favRows, _ := s.Store.ListFavorites(ctx, siteID, "book")
		favSet := make(map[string]bool, len(favRows))
		for _, fr := range favRows {
			if !fr.Deleted {
				favSet[db.NormalizePath(fr.RemotePath)] = true
			}
		}

		seenPath := map[string]bool{}
		var rawFiles []db.IndexedFile
		for _, sc := range bookScopes {
			cursor := ""
			for {
				page, err := s.Store.QueryIndexedPaged(ctx, siteID, sc.RootPath, booksHubExts, cursor, 500)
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

		books := make([]BookFeedItem, 0, len(rawFiles))
		readingCount := 0
		finishedCount := 0
		formatCounts := map[string]int{}

		for _, f := range rawFiles {
			norm := db.NormalizePath(f.RemotePath)
			ext := fileExtLower(f.Name)
			kind := classifyBookKind(ext)
			title, author := guessBookTitleAndAuthor(f.Name)
			pr := progByPath[norm]
			pct := pr.PositionSec * 100.0
			if pct > 100 {
				pct = 100
			}
			if pct >= 96 {
				finishedCount++
			} else if pct > 0.5 {
				readingCount++
			}
			badge := strings.ToUpper(ext)
			formatCounts[badge]++

			books = append(books, BookFeedItem{
				ID:              siteID + "::" + norm,
				SiteID:          siteID,
				RemotePath:      norm,
				DirPath:         db.NormalizePath(f.DirPath),
				Name:            f.Name,
				Title:           title,
				Author:          author,
				Ext:             ext,
				FormatBadge:     badge,
				Kind:            kind,
				Size:            f.Size,
				Modified:        int64(f.Modified),
				Sign:            f.Sign,
				ProgressPercent: pct,
				SavedCfi:        pr.CfiOrPage,
				LastReadAt:      pr.UpdatedAt,
				IsFavorite:      favSet[norm],
				CoverStyle:      legadoStyleIndex(title),
			})
		}

		sort.SliceStable(books, func(i, j int) bool {
			if books[i].LastReadAt != books[j].LastReadAt {
				return books[i].LastReadAt > books[j].LastReadAt
			}
			return strings.ToLower(books[i].Title) < strings.ToLower(books[j].Title)
		})

		// Read existing Legado 3.0 book-sources & web shelf cleanly from `s.Store.BookLibrary`
		var webSources []map[string]any
		var webBooks []map[string]any
		if libBytes, err := s.Store.BookLibrary(ctx, nil); err == nil && len(libBytes) > 2 {
			var lib struct {
				Sources []map[string]any `json:"sources"`
				Shelf   []map[string]any `json:"shelf"`
				Books   []map[string]any `json:"books"`
			}
			if json.Unmarshal(libBytes, &lib) == nil {
				webSources = lib.Sources
				if len(lib.Shelf) > 0 {
					webBooks = lib.Shelf
				} else {
					webBooks = lib.Books
				}
			}
		}
		if webSources == nil {
			webSources = make([]map[string]any, 0)
		}
		if webBooks == nil {
			webBooks = make([]map[string]any, 0)
		}

		_ = json.NewEncoder(w).Encode(map[string]any{
			"site_id":        siteID,
			"scopes":         bookScopes,
			"total_count":    len(books),
			"reading_count":  readingCount,
			"finished_count": finishedCount,
			"format_counts":  formatCounts,
			"books":          books,
			"sources_count":  len(webSources),
			"web_books":      webBooks,
			"sources":        webSources,
		})
	})

	// 6. Toggle Book Favorite
	s.mux.HandleFunc("/v1/books/favorite", func(w http.ResponseWriter, r *http.Request) {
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
			Kind:       "book",
			Deleted:    !req.Favorited,
			UpdatedAt:  float64(time.Now().Unix()),
		})
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "remote_path": norm, "favorited": req.Favorited})
	})

	// 7. Save Cloud Book Reading Progress (`/v1/books/progress`)
	s.mux.HandleFunc("/v1/books/progress", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		var req struct {
			SiteID     string  `json:"site_id"`
			RemotePath string  `json:"remote_path"`
			Fraction   float64 `json:"fraction"`
			Cfi        string  `json:"cfi"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 32*1024)).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		if strings.TrimSpace(req.SiteID) == "" {
			req.SiteID = "local-openlist"
		}
		if req.Fraction < 0 {
			req.Fraction = 0
		}
		if req.Fraction > 1 {
			req.Fraction = 1
		}
		if err := s.localLibrary().UpsertProgress(r.Context(), db.PlaybackProgress{
			SiteID:      req.SiteID,
			RemotePath:  db.NormalizePath(req.RemotePath),
			Kind:        "book",
			PositionSec: req.Fraction,
			DurationSec: 1.0,
			CfiOrPage:   req.Cfi,
			DeviceID:    s.syncConfig().DeviceID,
			UpdatedAt:   float64(time.Now().Unix()),
		}); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
	})

	// 8. Disk-Cached Real EPUB Cover + Cloned Aminark/legado-ios BookCoverArtwork Engine (`/v1/books/cover`)
	s.mux.HandleFunc("/v1/books/cover", func(w http.ResponseWriter, r *http.Request) {
		if !s.booksAssetAuthorized(r) {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		q := r.URL.Query()
		siteID := strings.TrimSpace(q.Get("site_id"))
		if siteID == "" {
			siteID = "local-openlist"
		}
		remotePath := db.NormalizePath(q.Get("path"))
		title := strings.TrimSpace(q.Get("title"))
		author := strings.TrimSpace(q.Get("author"))
		ext := strings.ToLower(strings.TrimSpace(q.Get("ext")))
		if title == "" && remotePath != "/" {
			title, author = guessBookTitleAndAuthor(path.Base(remotePath))
		}
		if ext == "" && remotePath != "/" {
			ext = fileExtLower(remotePath)
		}

		if remotePath == "/" {
			writeLegadoCoverSVG(w, title, author, ext, -1)
			return
		}

		cacheDir := filepath.Join(s.Store.DataDir(), "books-cover-cache")
		sum := sha256.Sum256([]byte("bcov1|" + siteID + "|" + remotePath))
		hexKey := hex.EncodeToString(sum[:])
		cacheFile := filepath.Join(cacheDir, hexKey+".jpg")

		if data, err := os.ReadFile(cacheFile); err == nil && len(data) > 64 {
			w.Header().Set("Content-Type", detectPhotoContentType(data, "jpg"))
			w.Header().Set("Cache-Control", "public, max-age=604800, immutable")
			w.Header().Set("X-Glass-Book-Cover", "HIT")
			_, _ = w.Write(data)
			return
		}

		waitCh, leader := acquireBookCoverInflight(hexKey)
		if !leader {
			select {
			case <-waitCh:
				if data, err := os.ReadFile(cacheFile); err == nil && len(data) > 64 {
					w.Header().Set("Content-Type", detectPhotoContentType(data, "jpg"))
					w.Header().Set("Cache-Control", "public, max-age=604800, immutable")
					w.Header().Set("X-Glass-Book-Cover", "HIT-COALESCED")
					_, _ = w.Write(data)
					return
				}
			case <-r.Context().Done():
				return
			}
			waitCh, leader = acquireBookCoverInflight(hexKey)
			if !leader {
				writeLegadoCoverSVG(w, title, author, ext, -1)
				return
			}
		}
		defer releaseBookCoverInflight(hexKey, waitCh)

		select {
		case bookCoverSem <- struct{}{}:
			defer func() { <-bookCoverSem }()
		case <-r.Context().Done():
			return
		}

		olURL, olTok := s.resolveOpenListSession(siteID, "", "")
		olURL = strings.TrimRight(strings.TrimSpace(olURL), "/")
		var coverBytes []byte

		if olURL != "" {
			// Tier 1: Sibling cover image in indexed directory (<stem>.jpg / <stem>-cover.jpg / cover.jpg)
			dirNorm := db.NormalizePath(path.Dir(remotePath))
			stemLow := strings.ToLower(strings.TrimSuffix(path.Base(remotePath), path.Ext(remotePath)))
			if sibPage, err := s.Store.QueryIndexedPaged(r.Context(), siteID, dirNorm, []string{"jpg", "jpeg", "png", "webp"}, "", 120); err == nil {
				var bestSibling string
				for _, sf := range sibPage.Items {
					if db.NormalizePath(sf.DirPath) != dirNorm {
						continue
					}
					sn := strings.ToLower(strings.TrimSuffix(sf.Name, path.Ext(sf.Name)))
					if sn == stemLow || sn == stemLow+"-cover" || sn == stemLow+"_cover" {
						bestSibling = sf.RemotePath
						break
					}
				}
				if bestSibling != "" {
					rawURL, thumbURL, sign := s.fetchOpenListFileMeta(r.Context(), olURL, olTok, bestSibling)
					for _, u := range uniqueNonEmpty(thumbURL, rawURL, buildOpenListProxyURL(olURL, bestSibling, sign)) {
						if b, ok := downloadPhotoBytes(r.Context(), u, olURL, olTok, 6<<20); ok {
							if resized, _, _, ok2 := buildResizedJpegThumbnail(b, 360); ok2 {
								coverBytes = resized
							} else {
								coverBytes = b
							}
							break
						}
					}
				}
			}

			// Tier 2: Pure-Go EPUB embedded cover extraction (<= 16 MiB EPUBs)
			if len(coverBytes) < 64 && ext == "epub" {
				rawURL, _, sign := s.fetchOpenListFileMeta(r.Context(), olURL, olTok, remotePath)
				for _, u := range uniqueNonEmpty(rawURL, buildOpenListProxyURL(olURL, remotePath, sign)) {
					if epubRaw, ok := downloadPhotoBytes(r.Context(), u, olURL, olTok, 16<<20); ok {
						if img := extractEpubCoverImage(epubRaw); len(img) > 64 {
							if resized, _, _, ok2 := buildResizedJpegThumbnail(img, 360); ok2 {
								coverBytes = resized
							} else {
								coverBytes = img
							}
						}
						break
					}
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
			w.Header().Set("X-Glass-Book-Cover", "MISS")
			_, _ = w.Write(coverBytes)
			return
		}

		// Tier 3: Exact Aminark/legado-ios BookCoverArtwork procedural literary cover SVG!
		w.Header().Set("X-Glass-Book-Cover", "LEGADO-PROCEDURAL")
		writeLegadoCoverSVG(w, title, author, ext, -1)
	})
}

// extractEpubCoverImage extracts the cover JPEG/PNG from an EPUB archive using pure Go stdlib `archive/zip` + `encoding/xml`.
func extractEpubCoverImage(epubBytes []byte) []byte {
	zr, err := zip.NewReader(bytes.NewReader(epubBytes), int64(len(epubBytes)))
	if err != nil {
		return nil
	}
	readZipFile := func(target string) []byte {
		clean := strings.TrimPrefix(path.Clean("/"+target), "/")
		for _, f := range zr.File {
			if strings.EqualFold(strings.TrimPrefix(path.Clean("/"+f.Name), "/"), clean) {
				rc, err := f.Open()
				if err != nil {
					return nil
				}
				b, _ := io.ReadAll(io.LimitReader(rc, 8<<20))
				rc.Close()
				return b
			}
		}
		return nil
	}

	// 1. Parse META-INF/container.xml -> OPF path
	opfPath := ""
	if cont := readZipFile("META-INF/container.xml"); len(cont) > 0 {
		var c struct {
			Rootfiles []struct {
				FullPath string `xml:"full-path,attr"`
			} `xml:"rootfiles>rootfile"`
		}
		if xml.Unmarshal(cont, &c) == nil && len(c.Rootfiles) > 0 {
			opfPath = c.Rootfiles[0].FullPath
		}
	}

	// 2. Parse OPF manifest & metadata to locate exact cover item
	if opfPath != "" {
		if opfBytes := readZipFile(opfPath); len(opfBytes) > 0 {
			var pkg struct {
				Metadata struct {
					Metas []struct {
						Name    string `xml:"name,attr"`
						Content string `xml:"content,attr"`
					} `xml:"meta"`
				} `xml:"metadata"`
				Manifest struct {
					Items []struct {
						ID         string `xml:"id,attr"`
						Href       string `xml:"href,attr"`
						MediaType  string `xml:"media-type,attr"`
						Properties string `xml:"properties,attr"`
					} `xml:"item"`
				} `xml:"manifest"`
			}
			if xml.Unmarshal(opfBytes, &pkg) == nil {
				coverID := ""
				for _, m := range pkg.Metadata.Metas {
					if strings.EqualFold(m.Name, "cover") && m.Content != "" {
						coverID = m.Content
						break
					}
				}
				opfDir := path.Dir(opfPath)
				if opfDir == "." {
					opfDir = ""
				}
				var coverHref string
				for _, it := range pkg.Manifest.Items {
					if strings.Contains(strings.ToLower(it.Properties), "cover-image") {
						coverHref = it.Href
						break
					}
					if coverID != "" && strings.EqualFold(it.ID, coverID) && strings.HasPrefix(strings.ToLower(it.MediaType), "image/") {
						coverHref = it.Href
					}
				}
				if coverHref != "" {
					fullCover := coverHref
					if opfDir != "" && !strings.HasPrefix(coverHref, "/") {
						fullCover = path.Join(opfDir, coverHref)
					}
					if b := readZipFile(fullCover); len(b) > 64 {
						return b
					}
				}
			}
		}
	}

	// 3. Fallback: scan zip entries for cover.(jpg|jpeg|png)
	for _, f := range zr.File {
		low := strings.ToLower(path.Base(f.Name))
		if strings.Contains(low, "cover") && (strings.HasSuffix(low, ".jpg") || strings.HasSuffix(low, ".jpeg") || strings.HasSuffix(low, ".png")) {
			rc, err := f.Open()
			if err == nil {
				b, _ := io.ReadAll(io.LimitReader(rc, 6<<20))
				rc.Close()
				if len(b) > 64 {
					return b
				}
			}
		}
	}
	return nil
}

// legadoStyleIndex reproduces Aminark/legado-ios BookCoverArtwork deterministic style hashing.
func legadoStyleIndex(title string) int {
	sum := 0
	for _, r := range title {
		sum += int(r)
	}
	if sum < 0 {
		sum = -sum
	}
	return sum % 6
}

// writeLegadoCoverSVG renders the exact Aminark/legado-ios BookCoverArtwork editorial procedural cover SVG.
func writeLegadoCoverSVG(w http.ResponseWriter, title, author, ext string, styleOverride int) {
	if strings.TrimSpace(title) == "" {
		title = "未命名图书"
	}
	style := styleOverride
	if style < 0 {
		style = legadoStyleIndex(title)
	}
	// Exact RGBs from Aminark/legado-ios DesignSystem.swift (styles 0..2) + 3 editorial literary palettes (3..5)
	palettes := []string{"#242629", "#385970", "#b57057", "#395448", "#2c3556", "#7a5e48"}
	bg := palettes[style%len(palettes)]
	const cw, ch = 180.0, 256.0
	esc := func(s string) string {
		return strings.NewReplacer("&", "&amp;", "<", "&lt;", ">", "&gt;", "\"", "&quot;").Replace(s)
	}

	// 3 Bezier contour waves at bottom (exact legado-ios geometry)
	var waves strings.Builder
	for i := 0; i < 3; i++ {
		y := ch * (0.78 + float64(i)*0.065)
		fmt.Fprintf(&waves, `<path d="M 0 %.1f C %.1f %.1f, %.1f %.1f, %.1f %.1f" fill="none" stroke="rgba(255,255,255,0.16)" stroke-width="1"/>`,
			y, cw*0.3, y+18, cw*0.7, y-10, cw, y+8)
	}

	var motif, titleSvg string
	fontFam := `"Songti SC","Noto Serif SC","STSong",Georgia,serif`
	runes := []rune(title)

	wrapLines := func(startX, startY float64, fs int) string {
		perLine := 5
		if len(runes) <= 4 {
			perLine = len(runes)
		}
		if perLine < 1 {
			perLine = 1
		}
		var sb strings.Builder
		lh := float64(fs) * 1.28
		lineIdx := 0
		for i := 0; i < len(runes) && lineIdx < 3; i += perLine {
			end := i + perLine
			if end > len(runes) {
				end = len(runes)
			}
			seg := string(runes[i:end])
			if lineIdx == 2 && end < len(runes) {
				seg += "…"
			}
			fmt.Fprintf(&sb, `<text x="%.1f" y="%.1f" fill="rgba(255,255,255,0.95)" font-family='%s' font-size="%d" font-weight="600">%s</text>`,
				startX, startY+float64(lineIdx)*lh, fontFam, fs, esc(seg))
			lineIdx++
		}
		if author != "" {
			ar := []rune(author)
			if len(ar) > 10 {
				author = string(ar[:10]) + "…"
			}
			fmt.Fprintf(&sb, `<text x="%.1f" y="%.1f" fill="rgba(255,255,255,0.72)" font-size="14">%s</text>`,
				startX, startY+float64(lineIdx)*lh+10, esc(author))
		}
		return sb.String()
	}

	switch style % 6 {
	case 0, 4: // Ink Night / Midnight Indigo: Vertical typography left + Warm ivory moon top-right
		mx, my, mr := cw*0.765, ch*0.245, cw*0.085
		if style%6 == 0 {
			motif = fmt.Sprintf(`<circle cx="%.1f" cy="%.1f" r="%.1f" fill="#e3decf"/>`, mx, my, mr)
		} else {
			motif = fmt.Sprintf(`<circle cx="%.1f" cy="%.1f" r="%.1f" fill="#e3decf"/><circle cx="%.1f" cy="%.1f" r="%.1f" fill="%s"/>`, mx, my, mr, mx+mr*0.42, my-mr*0.18, mr*0.86, bg)
		}
		maxCh := len(runes)
		if maxCh > 7 {
			maxCh = 7
		}
		var sb strings.Builder
		fs := 25.0
		lh := fs * 1.18
		for i := 0; i < maxCh; i++ {
			fmt.Fprintf(&sb, `<text x="%.1f" y="%.1f" fill="rgba(255,255,255,0.94)" font-family='%s' font-size="%.0f" font-weight="600">%s</text>`,
				cw*0.16, ch*0.17+float64(i)*lh, fontFam, fs, esc(string(runes[i])))
		}
		if author != "" {
			ar := []rune(author)
			if len(ar) > 8 {
				author = string(ar[:8]) + "…"
			}
			fmt.Fprintf(&sb, `<text x="%.1f" y="%.1f" fill="rgba(255,255,255,0.68)" font-size="13">%s</text>`,
				cw*0.16, ch*0.17+float64(maxCh)*lh+14, esc(author))
		}
		titleSvg = sb.String()
	case 1: // Constellation Slate: Polyline stars + mid-left title
		motif = `<polyline points="21.6,48.6 70.2,28.2 111.6,56.3 158.4,33.3 136.8,107.5 59.4,122.9" fill="none" stroke="rgba(255,255,255,0.28)" stroke-width="1"/>` +
			`<circle cx="21.6" cy="48.6" r="2" fill="rgba(255,255,255,0.84)"/><circle cx="70.2" cy="28.2" r="2" fill="rgba(255,255,255,0.84)"/>` +
			`<circle cx="111.6" cy="56.3" r="2" fill="rgba(255,255,255,0.84)"/><circle cx="158.4" cy="33.3" r="2" fill="rgba(255,255,255,0.84)"/>` +
			`<circle cx="136.8" cy="107.5" r="2" fill="rgba(255,255,255,0.84)"/><circle cx="59.4" cy="122.9" r="2" fill="rgba(255,255,255,0.84)"/>`
		titleSvg = wrapLines(cw*0.14, ch*0.50, 26)
	case 2, 5: // Terracotta Arch / Warm Linen Ochre
		if style%6 == 2 {
			motif = `<rect x="50.4" y="102.4" width="104.4" height="122.9" rx="52.2" fill="rgba(255,255,255,0.20)"/>`
		} else {
			motif = `<rect x="64.8" y="107.5" width="86.4" height="107.5" rx="6" fill="none" stroke="rgba(255,255,255,0.24)" stroke-width="1.5"/><circle cx="108" cy="161" r="23" fill="rgba(255,255,255,0.16)"/>`
		}
		titleSvg = wrapLines(cw*0.14, ch*0.21, 26)
	default: // Botanical Pine
		motif = `<circle cx="129.6" cy="148.5" r="46.8" fill="rgba(255,255,255,0.13)"/><path d="M 111.6 189.4 Q 129.6 133.1 151.2 102.4" fill="none" stroke="rgba(255,255,255,0.34)" stroke-width="1.4"/>`
		titleSvg = wrapLines(cw*0.14, ch*0.22, 26)
	}

	badge := ""
	if ext != "" {
		badge = fmt.Sprintf(`<rect x="122" y="222" width="44" height="20" rx="10" fill="rgba(0,0,0,0.34)"/><text x="144" y="236" text-anchor="middle" fill="rgba(255,255,255,0.92)" font-size="10" font-weight="700" font-family="-apple-system,sans-serif">%s</text>`, esc(strings.ToUpper(ext)))
	}

	svg := fmt.Sprintf(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 180 256">
<rect width="180" height="256" fill="%s"/>
<rect x="0" y="0" width="7" height="256" fill="rgba(0,0,0,0.18)"/>
%s%s%s%s
</svg>`, bg, motif, waves.String(), titleSvg, badge)

	w.Header().Set("Content-Type", "image/svg+xml; charset=utf-8")
	w.Header().Set("Cache-Control", "public, max-age=604800")
	_, _ = w.Write([]byte(svg))
}

func acquireBookCoverInflight(key string) (chan struct{}, bool) {
	bookCoverMu.Lock()
	defer bookCoverMu.Unlock()
	if ch, ok := bookCoverInflight[key]; ok {
		return ch, false
	}
	ch := make(chan struct{})
	bookCoverInflight[key] = ch
	return ch, true
}

func releaseBookCoverInflight(key string, ch chan struct{}) {
	bookCoverMu.Lock()
	if bookCoverInflight[key] == ch {
		delete(bookCoverInflight, key)
	}
	bookCoverMu.Unlock()
	close(ch)
}
