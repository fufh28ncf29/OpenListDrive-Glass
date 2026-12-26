package api

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/renamer"
	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/scraper"
)

// downloadCinemaImageCached fetches a TMDB/Bangumi image once and stores it in `cinema-img-cache`
// so both UI rendering and cloud `-poster.jpg` writeback share the exact same local disk cache.
func (s *Server) downloadCinemaImageCached(ctx context.Context, rawURL string) ([]byte, error) {
	u := strings.TrimSpace(rawURL)
	if u == "" || (!strings.HasPrefix(u, "http://") && !strings.HasPrefix(u, "https://")) {
		return nil, fmt.Errorf("invalid image url")
	}
	cacheDir := filepath.Join(s.Store.DataDir(), "cinema-img-cache")
	sum := sha256.Sum256([]byte(u))
	cacheFile := filepath.Join(cacheDir, hex.EncodeToString(sum[:])+".img")
	if data, err := os.ReadFile(cacheFile); err == nil && len(data) > 64 {
		return data, nil
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", photosBrowserUA)
	if strings.Contains(strings.ToLower(u), "doubanio.com") {
		req.Header.Set("Referer", "https://movie.douban.com/")
	}
	resp, err := cinemaImgHTTP.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, fmt.Errorf("image HTTP %d", resp.StatusCode)
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
	if err != nil || len(data) < 64 {
		return nil, fmt.Errorf("empty image body")
	}
	_ = os.MkdirAll(cacheDir, 0o755)
	tmp := cacheFile + ".tmp"
	if os.WriteFile(tmp, data, 0o644) == nil {
		_ = os.Rename(tmp, cacheFile)
	}
	return data, nil
}

// writebackSeriesAssetsToCloud uploads Kodi/Emby/Jellyfin/FileBrowser-compatible `.nfo` and `-poster.jpg`
// artwork back to the original OpenList cloud directories so:
// 1. File Management across Windows/macOS/iOS/Android displays TMDB posters/stills immediately with ZERO FFmpeg probes!
// 2. Other devices opening Cinema Hub hydrate directly from cloud `.nfo` + posters with ZERO redundant TMDB scraping!
// Self-shot (`video_personal`) folders are NEVER touched.
func (s *Server) writebackSeriesAssetsToCloud(
	ctx context.Context,
	siteID string,
	card *CinemaCard,
	details *scraper.RichSeriesDetails,
	richEps []scraper.RichEpisodeDetails,
	force bool,
	ol *renamer.OpenListClient,
) (written int, affectedDirs []string) {
	if ol == nil || card == nil || details == nil || card.Kind == "video_personal" || card.RootDir == "" || details.Title == "" {
		return 0, nil
	}

	// Build a set of already-existing cloud files under RootDir so we skip redundant uploads unless force=true.
	existingSet := map[string]bool{}
	if existingFiles, err := s.Store.QueryAllNonDirFilesUnderPrefix(ctx, siteID, card.RootDir); err == nil {
		for _, ef := range existingFiles {
			existingSet[strings.ToLower(db.NormalizePath(ef.RemotePath))] = true
		}
	}

	type uploadJob struct {
		remotePath string
		data       []byte
		imageURL   string // If data is empty, download via downloadCinemaImageCached
		fileType   int    // 4=text(.nfo), 5=image(.jpg/.png)
	}

	var jobs []uploadJob
	queued := map[string]bool{}
	addDataJob := func(remotePath string, data []byte, fileType int) {
		norm := db.NormalizePath(remotePath)
		low := strings.ToLower(norm)
		if len(data) == 0 || queued[low] {
			return
		}
		if !force && existingSet[low] {
			return
		}
		queued[low] = true
		jobs = append(jobs, uploadJob{remotePath: norm, data: data, fileType: fileType})
	}
	addImageJob := func(remotePath, imgURL string) {
		norm := db.NormalizePath(remotePath)
		low := strings.ToLower(norm)
		if strings.TrimSpace(imgURL) == "" || queued[low] {
			return
		}
		if !force && existingSet[low] {
			return
		}
		queued[low] = true
		jobs = append(jobs, uploadJob{remotePath: norm, imageURL: strings.TrimSpace(imgURL), fileType: 5})
	}

	seriesNFO := []byte(scraper.BuildRichSeriesNFO(details))
	rootDir := db.NormalizePath(card.RootDir)

	if card.Kind == "movie" {
		// Write per-version `<movieStem>.nfo` + `<movieStem>-poster.jpg` so FileBrowser skips FFmpeg!
		versions := card.Versions
		if len(versions) == 0 && card.PrimaryVideoPath != "" {
			versions = []CinemaEpisodeItem{{RemotePath: card.PrimaryVideoPath, DirPath: path.Dir(card.PrimaryVideoPath)}}
		}
		for _, v := range versions {
			vp := db.NormalizePath(v.RemotePath)
			ext := path.Ext(vp)
			stemPath := strings.TrimSuffix(vp, ext)
			addDataJob(stemPath+".nfo", seriesNFO, 4)
			if details.PosterURL != "" {
				addImageJob(stemPath+"-poster.jpg", details.PosterURL)
			}
		}
		// Also write Emby/Kodi folder-level poster.jpg & fanart.jpg inside dedicated single-movie folders
		if rootDir != "/" {
			if details.PosterURL != "" {
				addImageJob(path.Join(rootDir, "poster.jpg"), details.PosterURL)
			}
			if details.BackdropURL != "" {
				addImageJob(path.Join(rootDir, "fanart.jpg"), details.BackdropURL)
			}
		}
	} else {
		// TV / Anime series root: tvshow.nfo + poster.jpg + fanart.jpg + clearlogo.png
		addDataJob(path.Join(rootDir, "tvshow.nfo"), seriesNFO, 4)
		if details.PosterURL != "" {
			addImageJob(path.Join(rootDir, "poster.jpg"), details.PosterURL)
		}
		if details.BackdropURL != "" {
			addImageJob(path.Join(rootDir, "fanart.jpg"), details.BackdropURL)
		}
		if details.LogoURL != "" {
			addImageJob(path.Join(rootDir, "clearlogo.png"), details.LogoURL)
		}

		// Index rich episode metadata by (season, episode)
		epMetaBySE := make(map[[2]int]scraper.RichEpisodeDetails, len(richEps))
		for _, em := range richEps {
			epMetaBySE[[2]int{em.SeasonNum, em.EpisodeNum}] = em
		}

		// For EVERY episode file: write `<stem>.nfo` + `<stem>-poster.jpg` (TMDB 16:9 still -> Backdrop -> Poster)
		// This directly satisfies MediaSidecarMatcher on Windows/macOS/iOS/Android FileBrowser (ZERO FFmpeg!)
		// AND lets every other device hydrate episode metadata from OpenList with ZERO TMDB calls!
		for _, sg := range card.Seasons {
			for _, ep := range sg.Episodes {
				epPath := db.NormalizePath(ep.RemotePath)
				ext := path.Ext(epPath)
				stemPath := strings.TrimSuffix(epPath, ext)

				meta, ok := epMetaBySE[[2]int{ep.SeasonNum, ep.EpisodeNum}]
				if !ok {
					meta = scraper.RichEpisodeDetails{
						SeasonNum:  ep.SeasonNum,
						EpisodeNum: ep.EpisodeNum,
						Title:      ep.Title,
						Overview:   ep.Overview,
						StillURL:   ep.StillURL,
						AirDate:    ep.AirDate,
						RuntimeMin: ep.RuntimeMin,
						Rating:     ep.Rating,
					}
				}
				epNFO := []byte(scraper.BuildRichEpisodeNFO(details.Title, details.TmdbID, details.BangumiID, meta))
				addDataJob(stemPath+".nfo", epNFO, 4)

				artURL := strings.TrimSpace(meta.StillURL)
				if artURL == "" {
					artURL = strings.TrimSpace(details.BackdropURL)
				}
				if artURL == "" {
					artURL = strings.TrimSpace(details.PosterURL)
				}
				if artURL != "" {
					addImageJob(stemPath+"-poster.jpg", artURL)
				}
			}
		}
	}

	if len(jobs) == 0 {
		return 0, nil
	}

	// Execute uploads with a bounded 4-worker pool (gentle on Quark/115/Aliyun rate limits)
	const workers = 4
	jobCh := make(chan uploadJob, len(jobs))
	for _, j := range jobs {
		jobCh <- j
	}
	close(jobCh)

	var (
		mu          sync.Mutex
		uploaded    []db.IndexedFile
		dirSet      = map[string]bool{}
		okCount     atomic.Int32
		failCount   atomic.Int32
		nowSec      = float64(time.Now().Unix())
		wg          sync.WaitGroup
	)

	// Guard against runaway writeback timeouts (allow generous time for multi-season shows, bounded by parent ctx)
	wbCtx, cancel := context.WithTimeout(ctx, 180*time.Second)
	defer cancel()

	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for j := range jobCh {
				if wbCtx.Err() != nil {
					return
				}
				payload := j.data
				if len(payload) == 0 && j.imageURL != "" {
					b, err := s.downloadCinemaImageCached(wbCtx, j.imageURL)
					if err != nil || len(b) < 64 {
						failCount.Add(1)
						continue
					}
					payload = b
				}
				if err := ol.WriteFile(wbCtx, j.remotePath, payload); err != nil {
					failCount.Add(1)
					continue
				}
				okCount.Add(1)
				dirPath := db.NormalizePath(path.Dir(j.remotePath))
				mu.Lock()
				dirSet[dirPath] = true
				uploaded = append(uploaded, db.IndexedFile{
					SiteID:     siteID,
					DirPath:    dirPath,
					RemotePath: j.remotePath,
					Name:       path.Base(j.remotePath),
					IsDir:      false,
					Size:       int64(len(payload)),
					Modified:   nowSec,
					FileType:   j.fileType,
					CanWrite:   true,
				})
				mu.Unlock()
			}
		}()
	}
	wg.Wait()

	if len(uploaded) > 0 {
		_ = s.Store.UpsertIndexedFiles(ctx, uploaded)
	}
	affectedDirs = make([]string, 0, len(dirSet))
	for d := range dirSet {
		affectedDirs = append(affectedDirs, d)
	}
	sort.Strings(affectedDirs)

	written = int(okCount.Load())
	s.logDiag("INFO", "CinemaWriteback", fmt.Sprintf("series=%s written=%d failed=%d dirs=%d", details.Title, written, failCount.Load(), len(affectedDirs)))
	return written, affectedDirs
}

// hydrateCloudNFOs reads existing cloud `tvshow.nfo`, `<movie>.nfo`, and `<episode>.nfo` files from OpenList
// during `/v1/cinema/sync-scope` so ANY client (Windows/macOS/iOS/Android) automatically reuses metadata
// written by another device with ZERO redundant TMDB API calls!
func (s *Server) hydrateCloudNFOs(ctx context.Context, siteID string, scope db.LibraryScope, ol *renamer.OpenListClient) int {
	if ol == nil || strings.TrimSpace(scope.RootPath) == "" {
		return 0
	}
	files, err := s.Store.QueryAllNonDirFilesUnderPrefix(ctx, siteID, scope.RootPath)
	if err != nil || len(files) == 0 {
		return 0
	}

	existingSeries, _ := s.Store.ListSeriesMeta(ctx, siteID)
	existingEnr, _ := s.Store.ListEnrichments(ctx, siteID)

	// Partition files by directory
	nfoByPath := map[string]db.IndexedFile{}
	videosByDir := map[string][]db.IndexedFile{}
	var tvshowNFOs []db.IndexedFile

	for _, f := range files {
		norm := db.NormalizePath(f.RemotePath)
		f.RemotePath = norm
		f.DirPath = db.NormalizePath(path.Dir(norm))
		ext := strings.ToLower(path.Ext(f.Name))
		if ext == ".nfo" {
			nfoByPath[strings.ToLower(norm)] = f
			if strings.EqualFold(f.Name, "tvshow.nfo") {
				tvshowNFOs = append(tvshowNFOs, f)
			}
		} else if renamer.IsVideoFile(f.Name) {
			videosByDir[f.DirPath] = append(videosByDir[f.DirPath], f)
		}
	}

	hydrated := 0
	nowSec := float64(time.Now().Unix())
	seriesKeyByRoot := map[string]string{}

	// 1. Hydrate series roots from `tvshow.nfo`
	for _, nf := range tvshowNFOs {
		if ctx.Err() != nil {
			break
		}
		rootDir := nf.DirPath
		raw, err := ol.ReadFile(ctx, nf.RemotePath, 512*1024)
		if err != nil || len(raw) == 0 {
			continue
		}
		kind := scope.Kind
		if kind != "anime" {
			kind = "tv"
		}
		details := scraper.ParseRichSeriesNFO(string(raw), kind)
		if details == nil {
			continue
		}
		seriesKey := fmt.Sprintf("%s:%s", kind, normalizeSeriesKeyToken(details.Title))
		if details.TmdbID != nil && *details.TmdbID > 0 {
			seriesKey = fmt.Sprintf("tmdb:tv:%d", *details.TmdbID)
		} else if details.BangumiID != nil && *details.BangumiID > 0 {
			seriesKey = fmt.Sprintf("bgm:%d", *details.BangumiID)
		} else if details.DoubanID != nil && *details.DoubanID > 0 {
			seriesKey = fmt.Sprintf("douban:%d", *details.DoubanID)
		}
		seriesKeyByRoot[strings.ToLower(rootDir)] = seriesKey

		castJSON := "[]"
		if len(details.Cast) > 0 {
			if b, err := json.Marshal(details.Cast); err == nil {
				castJSON = string(b)
			}
		}

		// Preserve already richer local metadata if present, else upsert from cloud NFO
		prev, hasPrev := existingSeries[seriesKey]
		if !hasPrev || prev.PosterURL == "" || prev.Overview == "" || prev.Source == "filename" {
			_ = s.Store.UpsertSeriesMeta(ctx, db.CinemaSeriesMeta{
				SiteID:        siteID,
				SeriesKey:     seriesKey,
				Kind:          kind,
				Title:         details.Title,
				OriginalTitle: details.OriginalTitle,
				Tagline:       details.Tagline,
				Year:          details.Year,
				Overview:      details.Overview,
				Rating:        details.Rating,
				RuntimeMin:    details.RuntimeMin,
				TmdbID:        details.TmdbID,
				BangumiID:     details.BangumiID,
				PosterURL:     details.PosterURL,
				BackdropURL:   details.BackdropURL,
				LogoURL:       details.LogoURL,
				Genres:        details.Genres,
				CastJSON:      castJSON,
				Source:        "cloud_nfo",
				UpdatedAt:     nowSec,
			})
		}

		// Propagate series TMDB/Bangumi ID to every video under this tvshow root so all seasons stay unified!
		prefix := rootDir + "/"
		if rootDir == "/" {
			prefix = "/"
		}
		for dirPath, vids := range videosByDir {
			if dirPath != rootDir && !strings.HasPrefix(dirPath, prefix) {
				continue
			}
			for _, v := range vids {
				if cur, ok := existingEnr[v.RemotePath]; ok && cur.Source != "" && cur.Source != "filename" && cur.TmdbID != nil {
					continue
				}
				parsed := renamer.ParseMediaItem(v.DirPath, v.Name, kind)
				var sPtr, ePtr *int
				if parsed.Season > 0 {
					sv := parsed.Season
					sPtr = &sv
				}
				if parsed.Episode > 0 {
					ev := parsed.Episode
					ePtr = &ev
				}
				_ = s.localLibrary().UpsertEnrichment(ctx, db.MediaEnrichment{
					SiteID:        siteID,
					RemotePath:    v.RemotePath,
					Kind:          kind,
					Title:         details.Title,
					OriginalTitle: details.OriginalTitle,
					Year:          details.Year,
					Overview:      details.Overview,
					Rating:        details.Rating,
					TmdbID:        details.TmdbID,
					BangumiID:     details.BangumiID,
					SeasonNum:     sPtr,
					EpisodeNum:    ePtr,
					PosterURL:     details.PosterURL,
					BackdropURL:   details.BackdropURL,
					Genres:        details.Genres,
					CastJSON:      castJSON,
					Source:        "cloud_nfo",
					UpdatedAt:     nowSec,
				})
			}
		}
		hydrated++
	}

	// 2. Hydrate per-video sibling `<stem>.nfo` (movies, episodes, AND self-shot video_personal NFOs!)
	const maxSiblingNFOs = 180
	siblingRead := 0
	for _, vids := range videosByDir {
		for _, v := range vids {
			if ctx.Err() != nil || siblingRead >= maxSiblingNFOs {
				break
			}
			stemPath := strings.TrimSuffix(v.RemotePath, path.Ext(v.RemotePath))
			nfoItem, hasNFO := nfoByPath[strings.ToLower(stemPath+".nfo")]
			if !hasNFO {
				continue
			}
			if (scope.Kind == "movie" || scope.Kind == "video_personal") {
				if cur, ok := existingEnr[v.RemotePath]; ok && cur.Source != "" && cur.Source != "filename" && cur.Overview != "" {
					continue
				}
			}
			siblingRead++
			raw, err := ol.ReadFile(ctx, nfoItem.RemotePath, 256*1024)
			if err != nil || len(raw) == 0 {
				continue
			}
			xmlStr := string(raw)
			if scope.Kind == "movie" || scope.Kind == "video_personal" || strings.Contains(xmlStr, "<movie") {
				details := scraper.ParseRichSeriesNFO(xmlStr, scope.Kind)
				if details == nil {
					continue
				}
				castJSON := "[]"
				if len(details.Cast) > 0 {
					if b, err := json.Marshal(details.Cast); err == nil {
						castJSON = string(b)
					}
				}
				_ = s.localLibrary().UpsertEnrichment(ctx, db.MediaEnrichment{
					SiteID:        siteID,
					RemotePath:    v.RemotePath,
					Kind:          scope.Kind,
					Title:         details.Title,
					OriginalTitle: details.OriginalTitle,
					Year:          details.Year,
					Overview:      details.Overview,
					Rating:        details.Rating,
					TmdbID:        details.TmdbID,
					BangumiID:     details.BangumiID,
					PosterURL:     details.PosterURL,
					BackdropURL:   details.BackdropURL,
					Genres:        details.Genres,
					CastJSON:      castJSON,
					Source:        "cloud_nfo",
					UpdatedAt:     nowSec,
				})
				if scope.Kind == "movie" {
					sKey := fmt.Sprintf("movie:%s:", normalizeSeriesKeyToken(details.Title))
					if details.Year != nil && *details.Year > 0 {
						sKey = fmt.Sprintf("movie:%s:%d", normalizeSeriesKeyToken(details.Title), *details.Year)
					}
					if details.TmdbID != nil && *details.TmdbID > 0 {
						sKey = fmt.Sprintf("tmdb:movie:%d", *details.TmdbID)
					}
					_ = s.Store.UpsertSeriesMeta(ctx, db.CinemaSeriesMeta{
						SiteID:        siteID,
						SeriesKey:     sKey,
						Kind:          "movie",
						Title:         details.Title,
						OriginalTitle: details.OriginalTitle,
						Tagline:       details.Tagline,
						Year:          details.Year,
						Overview:      details.Overview,
						Rating:        details.Rating,
						RuntimeMin:    details.RuntimeMin,
						TmdbID:        details.TmdbID,
						BangumiID:     details.BangumiID,
						PosterURL:     details.PosterURL,
						BackdropURL:   details.BackdropURL,
						LogoURL:       details.LogoURL,
						Genres:        details.Genres,
						CastJSON:      castJSON,
						Source:        "cloud_nfo",
						UpdatedAt:     nowSec,
					})
				}
				hydrated++
			} else if epMeta, showTitle, tmdbPtr, bgmPtr := scraper.ParseRichEpisodeNFO(xmlStr); epMeta != nil {
				// Find matching seriesKey (from parent tvshow.nfo or episode NFO IDs)
				sKey := ""
				if tmdbPtr != nil && *tmdbPtr > 0 {
					sKey = fmt.Sprintf("tmdb:tv:%d", *tmdbPtr)
				} else if bgmPtr != nil && *bgmPtr > 0 {
					sKey = fmt.Sprintf("bgm:%d", *bgmPtr)
				} else {
					for rLow, k := range seriesKeyByRoot {
						if strings.HasPrefix(strings.ToLower(v.DirPath), rLow) {
							sKey = k
							break
						}
					}
					if sKey == "" && showTitle != "" {
						sKey = fmt.Sprintf("%s:%s", scope.Kind, normalizeSeriesKeyToken(showTitle))
					}
				}
				if sKey != "" && epMeta.EpisodeNum > 0 {
					_ = s.Store.UpsertEpisodeMeta(ctx, db.CinemaEpisodeMeta{
						SeriesKey:  sKey,
						SeasonNum:  epMeta.SeasonNum,
						EpisodeNum: epMeta.EpisodeNum,
						Title:      epMeta.Title,
						Overview:   epMeta.Overview,
						StillURL:   epMeta.StillURL,
						AirDate:    epMeta.AirDate,
						RuntimeMin: epMeta.RuntimeMin,
						Rating:     epMeta.Rating,
					})
					hydrated++
				}
			}
		}
	}

	if hydrated > 0 {
		s.logDiag("INFO", "CinemaHydrate", fmt.Sprintf("scope=%s hydrated=%d cloud NFO records (zero TMDB calls)", scope.RootPath, hydrated))
	}
	return hydrated
}
