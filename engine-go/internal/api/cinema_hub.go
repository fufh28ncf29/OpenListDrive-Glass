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
	"net/http"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/neoplayer"
	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/renamer"
	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/scraper"
)

//go:embed cinema_ui.html
var cinemaPage []byte

var cinemaImgHTTP = &http.Client{
	Timeout: 18 * time.Second,
	Transport: &http.Transport{
		Proxy:               proxyUnlessLocalhostOrLAN,
		MaxIdleConns:        24,
		MaxIdleConnsPerHost: 12,
		IdleConnTimeout:     60 * time.Second,
	},
}

func (s *Server) cinemaKey() string {
	hash := sha256.Sum256([]byte("glass-cinema:" + s.Token))
	return hex.EncodeToString(hash[:])
}

func (s *Server) authorizedCinema(reqPath, token string) bool {
	if strings.HasPrefix(reqPath, "/v1/cinema/") ||
		reqPath == "/v1/favorites" ||
		reqPath == "/v1/progress" ||
		reqPath == "/v1/scopes" {
		return subtle.ConstantTimeCompare([]byte(token), []byte(s.cinemaKey())) == 1
	}
	return false
}

func (s *Server) cinemaImgAuthorized(r *http.Request) bool {
	if s.Token == "" {
		return true
	}
	k := strings.TrimSpace(r.URL.Query().Get("k"))
	if k != "" && subtle.ConstantTimeCompare([]byte(k), []byte(s.cinemaKey())) == 1 {
		return true
	}
	got := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
	if got == s.Token || subtle.ConstantTimeCompare([]byte(got), []byte(s.cinemaKey())) == 1 {
		return true
	}
	return false
}

func (s *Server) setOpenListSession(siteID, openListURL, openListToken string) {
	u := strings.TrimRight(strings.TrimSpace(openListURL), "/")
	if u == "" {
		return
	}
	if strings.TrimSpace(siteID) == "" {
		siteID = "local-openlist"
	}
	s.cinemaMu.Lock()
	if s.cinemaSessions == nil {
		s.cinemaSessions = make(map[string]cinemaOpenListSession)
	}
	s.cinemaSessions[siteID] = cinemaOpenListSession{
		OpenListURL:   u,
		OpenListToken: strings.TrimSpace(openListToken),
		UpdatedAt:     time.Now(),
	}
	s.cinemaMu.Unlock()
}

func (s *Server) resolveOpenListSession(siteID, explicitURL, explicitToken string) (string, string) {
	u := strings.TrimRight(strings.TrimSpace(explicitURL), "/")
	t := strings.TrimSpace(explicitToken)
	if u != "" {
		return u, t
	}
	s.cinemaMu.RLock()
	defer s.cinemaMu.RUnlock()
	if sess, ok := s.cinemaSessions[siteID]; ok && sess.OpenListURL != "" {
		return sess.OpenListURL, sess.OpenListToken
	}
	var latest cinemaOpenListSession
	for _, sess := range s.cinemaSessions {
		if sess.OpenListURL != "" && sess.UpdatedAt.After(latest.UpdatedAt) {
			latest = sess
		}
	}
	return latest.OpenListURL, latest.OpenListToken
}

func (s *Server) effectiveScraperConfig(ctx context.Context, apiKey, apiBase, imageBase, bangumiBase string) scraper.Config {
	saved, _ := s.Store.GetCinemaSettings(ctx)
	cfg := scraper.Config{
		TmdbAPIKey:    saved.TmdbAPIKey,
		TmdbAPIBase:   saved.TmdbAPIBase,
		TmdbImageBase: saved.TmdbImageBase,
		BangumiBase:   saved.BangumiAPIBase,
	}
	if strings.TrimSpace(apiKey) != "" {
		cfg.TmdbAPIKey = strings.TrimSpace(apiKey)
	}
	if strings.TrimSpace(apiBase) != "" {
		cfg.TmdbAPIBase = strings.TrimRight(strings.TrimSpace(apiBase), "/")
	}
	if strings.TrimSpace(imageBase) != "" {
		cfg.TmdbImageBase = strings.TrimRight(strings.TrimSpace(imageBase), "/")
	}
	if strings.TrimSpace(bangumiBase) != "" {
		cfg.BangumiBase = strings.TrimRight(strings.TrimSpace(bangumiBase), "/")
	}
	return cfg
}

// --- Aggregated Cinema Models (Infuse / Tsukimi / Emby Grade) ---

type CinemaEpisodeItem struct {
	RemotePath     string                `json:"remote_path"`
	DirPath        string                `json:"dir_path"`
	Name           string                `json:"name"`
	Size           int64                 `json:"size"`
	Modified       float64               `json:"modified,omitempty"`
	Sign           string                `json:"sign,omitempty"`
	SeasonNum      int                   `json:"season_num"`
	EpisodeNum     int                   `json:"episode_num"`
	Title          string                `json:"title"`
	Overview       string                `json:"overview,omitempty"`
	StillURL       string                `json:"still_url,omitempty"`
	SidecarImgPath string                `json:"sidecar_img_path,omitempty"`
	ThumbURL       string                `json:"thumb_url,omitempty"`
	AirDate        string                `json:"air_date,omitempty"`
	RuntimeMin     int                   `json:"runtime_min,omitempty"`
	Rating         *float64              `json:"rating,omitempty"`
	Badges         neoplayer.MediaBadges `json:"badges"`
	PositionSec    float64               `json:"position_sec"`
	DurationSec    float64               `json:"duration_sec"`
	ProgressPct    int                   `json:"progress_pct"`
	RemainingMin   int                   `json:"remaining_min"`
	Watched        bool                  `json:"watched"`
	InProgress     bool                  `json:"in_progress"`
	UpdatedAt      float64               `json:"updated_at,omitempty"`
	VersionLabel   string                `json:"version_label,omitempty"`
	LocalSubtitles []string              `json:"local_subtitles,omitempty"`
}

type CinemaSeasonGroup struct {
	SeasonNum      int                 `json:"season_num"`
	Label          string              `json:"label"`
	EpisodesCount  int                 `json:"episodes_count"`
	UnwatchedCount int                 `json:"unwatched_count"`
	Episodes       []CinemaEpisodeItem `json:"episodes"`
}

type CinemaCard struct {
	SeriesKey        string                `json:"series_key"`
	Kind             string                `json:"kind"` // movie | tv | anime | video_personal
	ScopeID          string                `json:"scope_id"`
	ScopeLabel       string                `json:"scope_label"`
	RootDir          string                `json:"root_dir"`
	Title            string                `json:"title"`
	OriginalTitle    string                `json:"original_title,omitempty"`
	Tagline          string                `json:"tagline,omitempty"`
	Year             *int                  `json:"year,omitempty"`
	Overview         string                `json:"overview,omitempty"`
	Rating           *float64              `json:"rating,omitempty"`
	RuntimeMin       int                   `json:"runtime_min,omitempty"`
	Genres           string                `json:"genres,omitempty"`
	TmdbID           *int                  `json:"tmdb_id,omitempty"`
	BangumiID        *int                  `json:"bangumi_id,omitempty"`
	PosterURL        string                `json:"poster_url,omitempty"`
	BackdropURL      string                `json:"backdrop_url,omitempty"`
	LogoURL          string                `json:"logo_url,omitempty"`
	SidecarPoster    string                `json:"sidecar_poster,omitempty"`
	SidecarBackdrop  string                `json:"sidecar_backdrop,omitempty"`
	ThumbURL         string                `json:"thumb_url,omitempty"`
	Source           string                `json:"source,omitempty"`
	ManualLocked     bool                  `json:"manual_locked,omitempty"`
	Badges           neoplayer.MediaBadges `json:"badges"`
	IsUHDHDR         bool                  `json:"is_uhd_hdr"`
	Favorite         bool                  `json:"favorite"`
	Watched          bool                  `json:"watched"`
	SeasonsCount     int                   `json:"seasons_count"`
	EpisodesCount    int                   `json:"episodes_count"`
	UnwatchedCount   int                   `json:"unwatched_count"`
	VersionsCount    int                   `json:"versions_count"`
	LatestModified   float64               `json:"latest_modified"`
	LastPlayedAt     float64               `json:"last_played_at"`
	NextUp           *CinemaEpisodeItem    `json:"next_up,omitempty"`
	Cast             []scraper.CastMember  `json:"cast,omitempty"`
	Seasons          []CinemaSeasonGroup   `json:"seasons,omitempty"`
	Versions         []CinemaEpisodeItem   `json:"versions,omitempty"`
	AllRemotePaths   []string              `json:"all_remote_paths,omitempty"`
	SearchQueryHint  string                `json:"search_query_hint,omitempty"`
	AltTitleHint     string                `json:"alt_title_hint,omitempty"`
	ExplicitIDs      scraper.ExplicitIDs   `json:"explicit_ids,omitempty"`
	PrimaryVideoPath string                `json:"primary_video_path,omitempty"`
}

type CinemaContinueItem struct {
	SeriesKey      string                `json:"series_key"`
	Kind           string                `json:"kind"`
	Title          string                `json:"title"`
	Subtitle       string                `json:"subtitle"`
	EpisodeLabel   string                `json:"episode_label,omitempty"`
	RemotePath     string                `json:"remote_path"`
	Name           string                `json:"name"`
	Sign           string                `json:"sign,omitempty"`
	Size           int64                 `json:"size"`
	StillURL       string                `json:"still_url,omitempty"`
	BackdropURL    string                `json:"backdrop_url,omitempty"`
	PosterURL      string                `json:"poster_url,omitempty"`
	SidecarImgPath string                `json:"sidecar_img_path,omitempty"`
	ThumbURL       string                `json:"thumb_url,omitempty"`
	LogoURL        string                `json:"logo_url,omitempty"`
	Rating         *float64              `json:"rating,omitempty"`
	Year           *int                  `json:"year,omitempty"`
	Overview       string                `json:"overview,omitempty"`
	Badges         neoplayer.MediaBadges `json:"badges"`
	PositionSec    float64               `json:"position_sec"`
	DurationSec    float64               `json:"duration_sec"`
	ProgressPct    int                   `json:"progress_pct"`
	RemainingMin   int                   `json:"remaining_min"`
	UpdatedAt      float64               `json:"updated_at"`
}

type cinemaLibraryData struct {
	SiteID           string
	Scopes           []db.LibraryScope
	Hero             []CinemaCard
	ContinueWatching []CinemaContinueItem
	UHDHDR           []CinemaCard
	TopRated         []CinemaCard
	Shows            []CinemaCard
	Movies           []CinemaCard
	Anime            []CinemaCard
	Personal         []CinemaCard
	Favorites        []CinemaCard
	CardsByKey       map[string]*CinemaCard
	TotalFiles       int
	TmdbConfigured   bool
}

func isCinemaScopeKind(kind string) bool {
	switch strings.ToLower(strings.TrimSpace(kind)) {
	case "movie", "tv", "anime", "video_personal":
		return true
	default:
		return false
	}
}

func normalizeSeriesKeyToken(s string) string {
	var b strings.Builder
	for _, r := range strings.ToLower(strings.TrimSpace(s)) {
		if unicode.IsLetter(r) || unicode.IsDigit(r) {
			b.WriteRune(r)
		}
	}
	res := b.String()
	if res == "" {
		return "untitled"
	}
	return res
}

func isImageExt(ext string) bool {
	switch strings.ToLower(ext) {
	case ".jpg", ".jpeg", ".png", ".webp":
		return true
	default:
		return false
	}
}

func isSubtitleExt(ext string) bool {
	switch strings.ToLower(ext) {
	case ".srt", ".ass", ".ssa", ".vtt", ".sub", ".sup":
		return true
	default:
		return false
	}
}

func qualityRank(b neoplayer.MediaBadges, size int64) int64 {
	var score int64
	switch b.Resolution {
	case "4K":
		score += 4000
	case "1080p":
		score += 2000
	case "720p":
		score += 1000
	}
	switch b.HDR {
	case "Dolby Vision":
		score += 500
	case "HDR10+":
		score += 400
	case "HDR10":
		score += 300
	case "10bit":
		score += 100
	}
	switch b.Source {
	case "REMUX":
		score += 350
	case "BluRay":
		score += 250
	case "WEB-DL":
		score += 150
	}
	switch b.Audio {
	case "Atmos":
		score += 200
	case "TrueHD", "DTS-HD":
		score += 150
	}
	return score*1000 + size/(1024*1024)
}

func hasUHDOrHDR(b neoplayer.MediaBadges) bool {
	if b.Resolution == "4K" {
		return true
	}
	switch b.HDR {
	case "Dolby Vision", "HDR10+", "HDR10":
		return true
	}
	if b.Audio == "Atmos" {
		return true
	}
	return false
}

func formatVersionLabel(b neoplayer.MediaBadges, size int64) string {
	parts := append([]string{}, b.Pills...)
	if size > 0 {
		gb := float64(size) / (1024 * 1024 * 1024)
		if gb >= 1.0 {
			parts = append(parts, fmt.Sprintf("%.1f GB", gb))
		} else {
			parts = append(parts, fmt.Sprintf("%.0f MB", float64(size)/(1024*1024)))
		}
	}
	if len(parts) == 0 {
		return "原画直链"
	}
	return strings.Join(parts, " · ")
}

func formatEpisodeCode(season, ep int) string {
	if season <= 0 && ep <= 0 {
		return ""
	}
	if season <= 0 {
		return fmt.Sprintf("E%02d", ep)
	}
	return fmt.Sprintf("S%02dE%02d", season, ep)
}

func computeProgressMetrics(pos, dur float64, explicitWatched bool) (pct int, remMin int, watched bool, inProgress bool) {
	if dur > 0 {
		ratio := pos / dur
		if ratio < 0 {
			ratio = 0
		}
		if ratio > 1 {
			ratio = 1
		}
		pct = int(math.Round(ratio * 100))
		remSec := dur - pos
		if remSec > 0 {
			remMin = int(math.Ceil(remSec / 60.0))
		}
	}
	watched = explicitWatched || (dur > 60 && pos/dur >= 0.90)
	inProgress = !watched && pos >= 15 && (dur == 0 || pos/dur < 0.90)
	return pct, remMin, watched, inProgress
}

func (s *Server) buildCinemaLibrary(ctx context.Context, siteID string) (*cinemaLibraryData, error) {
	if strings.TrimSpace(siteID) == "" {
		siteID = "local-openlist"
	}
	allScopes, err := s.Store.ListScopes(ctx, siteID, "")
	if err != nil {
		return nil, err
	}
	var scopes []db.LibraryScope
	for _, sc := range allScopes {
		if isCinemaScopeKind(sc.Kind) {
			scopes = append(scopes, sc)
		}
	}

	settings, _ := s.Store.GetCinemaSettings(ctx)
	lib := &cinemaLibraryData{
		SiteID:         siteID,
		Scopes:         scopes,
		CardsByKey:     make(map[string]*CinemaCard),
		TmdbConfigured: strings.TrimSpace(settings.TmdbAPIKey) != "",
	}
	if len(scopes) == 0 {
		return lib, nil
	}

	// Collect all non-dir files under active cinema scopes; most specific (longest RootPath) wins on overlap.
	type scopedFile struct {
		file  db.IndexedFile
		scope db.LibraryScope
	}
	dedup := make(map[string]scopedFile)
	for _, sc := range scopes {
		files, qErr := s.Store.QueryAllNonDirFilesUnderPrefix(ctx, siteID, sc.RootPath)
		if qErr != nil {
			continue
		}
		for _, f := range files {
			norm := db.NormalizePath(f.RemotePath)
			f.RemotePath = norm
			if f.DirPath == "" {
				f.DirPath = path.Dir(norm)
			} else {
				f.DirPath = db.NormalizePath(f.DirPath)
			}
			if prev, exists := dedup[norm]; !exists || len(sc.RootPath) > len(prev.scope.RootPath) {
				dedup[norm] = scopedFile{file: f, scope: sc}
			}
		}
	}

	// Index sidecar posters, backdrops & subtitles per directory (zero extra network I/O!)
	dirPoster := map[string]string{}
	dirBackdrop := map[string]string{}
	stemPoster := map[string]string{}
	dirSubtitles := map[string][]string{}

	var videos []scopedFile
	for _, sf := range dedup {
		f := sf.file
		ext := strings.ToLower(path.Ext(f.Name))
		if renamer.IsVideoFile(f.Name) {
			videos = append(videos, sf)
			continue
		}
		lowerName := strings.ToLower(f.Name)
		if isImageExt(ext) {
			stem := strings.TrimSuffix(lowerName, ext)
			switch stem {
			case "poster", "folder", "cover":
				if _, ok := dirPoster[f.DirPath]; !ok {
					dirPoster[f.DirPath] = f.RemotePath
				}
			case "fanart", "backdrop":
				if _, ok := dirBackdrop[f.DirPath]; !ok {
					dirBackdrop[f.DirPath] = f.RemotePath
				}
			default:
				if strings.HasSuffix(stem, "-poster") {
					base := strings.TrimSuffix(stem, "-poster")
					stemPoster[f.DirPath+"/"+base] = f.RemotePath
				} else if strings.HasSuffix(stem, "-thumb") {
					base := strings.TrimSuffix(stem, "-thumb")
					if _, ok := stemPoster[f.DirPath+"/"+base]; !ok {
						stemPoster[f.DirPath+"/"+base] = f.RemotePath
					}
				} else if _, ok := stemPoster[f.DirPath+"/"+stem]; !ok {
					stemPoster[f.DirPath+"/"+stem] = f.RemotePath
				}
			}
		} else if isSubtitleExt(ext) {
			dirSubtitles[f.DirPath] = append(dirSubtitles[f.DirPath], f.RemotePath)
		}
	}
	lib.TotalFiles = len(videos)

	seriesMetaMap, _ := s.Store.ListSeriesMeta(ctx, siteID)
	enrichmentMap, _ := s.Store.ListEnrichments(ctx, siteID)
	progressRows, _ := s.Store.ListRecentProgress(ctx, siteID, "video", 2000)
	watchedMap, _ := s.Store.ListWatched(ctx, siteID)
	favRows, _ := s.Store.ListFavorites(ctx, siteID, "video")

	progressMap := make(map[string]db.PlaybackProgress, len(progressRows))
	for _, p := range progressRows {
		progressMap[db.NormalizePath(p.RemotePath)] = p
	}
	favMap := make(map[string]bool, len(favRows))
	for _, fv := range favRows {
		favMap[db.NormalizePath(fv.RemotePath)] = true
	}

	// Accumulate files into cards (1 card per TV Series, 1 card per Movie, separate personal cards)
	type cardAccum struct {
		card       *CinemaCard
		seasonMap  map[int][]CinemaEpisodeItem
		versions   []CinemaEpisodeItem
		bestQScore int64
	}
	accMap := map[string]*cardAccum{}

	for _, sf := range videos {
		f := sf.file
		sc := sf.scope
		ext := path.Ext(f.Name)
		stem := strings.TrimSuffix(f.Name, ext)
		lowerStem := strings.ToLower(stem)
		badges := neoplayer.ExtractMediaBadges(f.Name)
		prog := progressMap[f.RemotePath]
		pct, remMin, watched, inProg := computeProgressMetrics(prog.PositionSec, prog.DurationSec, watchedMap[f.RemotePath])
		sidecarImg := stemPoster[f.DirPath+"/"+lowerStem]
		dirImg := dirPoster[f.DirPath]
		parentDir := db.NormalizePath(path.Dir(f.DirPath))
		if dirImg == "" && parentDir != "/" {
			dirImg = dirPoster[parentDir]
		}
		dirFan := dirBackdrop[f.DirPath]
		if dirFan == "" && parentDir != "/" {
			dirFan = dirBackdrop[parentDir]
		}
		enr, hasEnr := enrichmentMap[f.RemotePath]

		// Match local subtitles sharing the video stem
		var matchedSubs []string
		for _, subPath := range dirSubtitles[f.DirPath] {
			subName := strings.ToLower(path.Base(subPath))
			if strings.HasPrefix(subName, lowerStem) {
				matchedSubs = append(matchedSubs, subPath)
			}
		}

		// STRICT ISOLATION: Self-shot / personal videos NEVER merge into TV/Movie and NEVER scrape TMDB!
		if sc.Kind == "video_personal" {
			key := "personal:" + f.RemotePath
			title := stem
			overview := ""
			var yr *int
			if hasEnr && (enr.Source == "cloud_nfo" || enr.ManualLocked) && strings.TrimSpace(enr.Title) != "" {
				title = enr.Title
				overview = enr.Overview
				yr = enr.Year
			}
			ep := CinemaEpisodeItem{
				RemotePath:     f.RemotePath,
				DirPath:        f.DirPath,
				Name:           f.Name,
				Size:           f.Size,
				Modified:       f.Modified,
				Sign:           f.Sign,
				Title:          title,
				Overview:       overview,
				SidecarImgPath: sidecarImg,
				ThumbURL:       f.Thumb,
				Badges:         badges,
				PositionSec:    prog.PositionSec,
				DurationSec:    prog.DurationSec,
				ProgressPct:    pct,
				RemainingMin:   remMin,
				Watched:        watched,
				InProgress:     inProg,
				UpdatedAt:      prog.UpdatedAt,
				VersionLabel:   formatVersionLabel(badges, f.Size),
				LocalSubtitles: matchedSubs,
			}
			fav := favMap[f.RemotePath] || favMap["/series/"+key]
			card := &CinemaCard{
				SeriesKey:        key,
				Kind:             "video_personal",
				ScopeID:          sc.ScopeID,
				ScopeLabel:       sc.Label,
				RootDir:          f.DirPath,
				Title:            title,
				Year:             yr,
				Overview:         overview,
				SidecarPoster:    sidecarImg,
				SidecarBackdrop:  sidecarImg,
				ThumbURL:         f.Thumb,
				Source:           "local_personal",
				Badges:           badges,
				IsUHDHDR:         hasUHDOrHDR(badges),
				Favorite:         fav,
				Watched:          watched,
				EpisodesCount:    1,
				VersionsCount:    1,
				LatestModified:   f.Modified,
				LastPlayedAt:     prog.UpdatedAt,
				NextUp:           &ep,
				Versions:         []CinemaEpisodeItem{ep},
				AllRemotePaths:   []string{f.RemotePath},
				PrimaryVideoPath: f.RemotePath,
			}
			if !watched {
				card.UnwatchedCount = 1
			}
			lib.Personal = append(lib.Personal, *card)
			lib.CardsByKey[key] = card
			if inProg {
				lib.ContinueWatching = append(lib.ContinueWatching, CinemaContinueItem{
					SeriesKey:      key,
					Kind:           "video_personal",
					Title:          title,
					Subtitle:       fmt.Sprintf("自摄视频 · 剩余 %d 分钟", remMin),
					RemotePath:     f.RemotePath,
					Name:           f.Name,
					Sign:           f.Sign,
					Size:           f.Size,
					SidecarImgPath: sidecarImg,
					ThumbURL:       f.Thumb,
					Badges:         badges,
					PositionSec:    prog.PositionSec,
					DurationSec:    prog.DurationSec,
					ProgressPct:    pct,
					RemainingMin:   remMin,
					UpdatedAt:      prog.UpdatedAt,
				})
			}
			if fav {
				lib.Favorites = append(lib.Favorites, *card)
			}
			continue
		}

		// Movies, TV Series & Anime: group into ONE card per Series / Movie!
		parsed := renamer.ParseMediaItem(f.DirPath, f.Name, sc.Kind)
		cardKind := sc.Kind
		if cardKind != "movie" && cardKind != "anime" {
			cardKind = "tv"
		}

		seasonNum := parsed.Season
		episodeNum := parsed.Episode
		if seasonNum == 0 && hasEnr && enr.SeasonNum != nil {
			seasonNum = *enr.SeasonNum
		}
		if episodeNum == 0 && hasEnr && enr.EpisodeNum != nil {
			episodeNum = *enr.EpisodeNum
		}
		if cardKind != "movie" && seasonNum == 0 && episodeNum > 0 {
			seasonNum = 1
		}

		baseName := strings.TrimSpace(parsed.SeriesName)
		if baseName == "" {
			baseName = renamer.CleanTitleFragment(path.Base(f.DirPath))
		}
		if baseName == "" {
			baseName = stem
		}

		// Compute deterministic SeriesKey: explicit path IDs (`tmdb-1061474`) or persisted TMDB/Bangumi/Douban IDs
		// unite ALL seasons & versions across directories cleanly!
		var seriesKey string
		if hasEnr && enr.TmdbID != nil && *enr.TmdbID > 0 {
			mediaBucket := "tv"
			if cardKind == "movie" {
				mediaBucket = "movie"
			}
			seriesKey = fmt.Sprintf("tmdb:%s:%d", mediaBucket, *enr.TmdbID)
		} else if hasEnr && enr.BangumiID != nil && *enr.BangumiID > 0 {
			seriesKey = fmt.Sprintf("bgm:%d", *enr.BangumiID)
		} else if parsed.ExplicitIDs.TmdbID > 0 {
			mediaBucket := "tv"
			if cardKind == "movie" {
				mediaBucket = "movie"
			}
			seriesKey = fmt.Sprintf("tmdb:%s:%d", mediaBucket, parsed.ExplicitIDs.TmdbID)
		} else if parsed.ExplicitIDs.BangumiID > 0 {
			seriesKey = fmt.Sprintf("bgm:%d", parsed.ExplicitIDs.BangumiID)
		} else if parsed.ExplicitIDs.DoubanID > 0 {
			seriesKey = fmt.Sprintf("douban:%d", parsed.ExplicitIDs.DoubanID)
		} else if cardKind == "movie" {
			seriesKey = fmt.Sprintf("movie:%s:%s", normalizeSeriesKeyToken(baseName), parsed.Year)
		} else {
			seriesKey = fmt.Sprintf("%s:%s", cardKind, normalizeSeriesKeyToken(baseName))
		}

		acc, exists := accMap[seriesKey]
		if !exists {
			// Pick series/movie root dir (lift out of metadata-only `tmdb-1061474`, quality-only, or Season folders!)
			seriesRootDir := f.DirPath
			for up := 0; up < 3 && seriesRootDir != "/" && seriesRootDir != sc.RootPath; up++ {
				curBase := path.Base(seriesRootDir)
				upDir := db.NormalizePath(path.Dir(seriesRootDir))
				if upDir == "/" || renamer.IsGenericBucketDir(path.Base(upDir)) {
					break
				}
				_, isSeasonDir := renamer.ParseSeasonToken(curBase)
				if isSeasonDir || renamer.IsMetadataOnlyDir(curBase) || renamer.CleanTitleFragment(curBase) == "" {
					seriesRootDir = upDir
					continue
				}
				if _, _, hasSH := renamer.ExtractDirHints(seriesRootDir); hasSH && cardKind != "movie" {
					if strings.Contains(strings.ToLower(path.Base(upDir)), strings.ToLower(baseName)) {
						seriesRootDir = upDir
						continue
					}
				}
				break
			}

			var yrPtr *int
			if y, err := strconv.Atoi(parsed.Year); err == nil && y > 1880 {
				yrPtr = &y
			}

			card := &CinemaCard{
				SeriesKey:        seriesKey,
				Kind:             cardKind,
				ScopeID:          sc.ScopeID,
				ScopeLabel:       sc.Label,
				RootDir:          seriesRootDir,
				Title:            baseName,
				Year:             yrPtr,
				SidecarPoster:    dirImg,
				SidecarBackdrop:  dirFan,
				ThumbURL:         f.Thumb,
				SearchQueryHint:  baseName,
				AltTitleHint:     parsed.AltTitle,
				ExplicitIDs:      parsed.ExplicitIDs,
				PrimaryVideoPath: f.RemotePath,
			}
			if card.SidecarPoster == "" {
				card.SidecarPoster = sidecarImg
			}

			// Apply rich CinemaSeriesMeta if available (ClearLogo, Backdrop, Cast, Tagline, Runtime!)
			if sm, ok := seriesMetaMap[seriesKey]; ok {
				if sm.Title != "" {
					card.Title = sm.Title
				}
				card.OriginalTitle = sm.OriginalTitle
				card.Tagline = sm.Tagline
				if sm.Year != nil {
					card.Year = sm.Year
				}
				card.Overview = sm.Overview
				card.Rating = sm.Rating
				card.RuntimeMin = sm.RuntimeMin
				card.Genres = sm.Genres
				card.TmdbID = sm.TmdbID
				card.BangumiID = sm.BangumiID
				card.PosterURL = sm.PosterURL
				card.BackdropURL = sm.BackdropURL
				card.LogoURL = sm.LogoURL
				card.Source = sm.Source
				card.ManualLocked = sm.ManualLocked
				if sm.CastJSON != "" && sm.CastJSON != "[]" {
					_ = json.Unmarshal([]byte(sm.CastJSON), &card.Cast)
				}
			} else if hasEnr && enr.Source != "filename" && enr.Source != "" {
				if enr.Title != "" {
					card.Title = enr.Title
				}
				card.OriginalTitle = enr.OriginalTitle
				if enr.Year != nil {
					card.Year = enr.Year
				}
				card.Overview = enr.Overview
				card.Rating = enr.Rating
				card.Genres = enr.Genres
				card.TmdbID = enr.TmdbID
				card.BangumiID = enr.BangumiID
				card.PosterURL = enr.PosterURL
				card.BackdropURL = enr.BackdropURL
				card.Source = enr.Source
				card.ManualLocked = enr.ManualLocked
			}

			acc = &cardAccum{
				card:      card,
				seasonMap: map[int][]CinemaEpisodeItem{},
			}
			accMap[seriesKey] = acc
		}

		// Track best technical badges & freshest timestamps across all files in this series/movie
		qScore := qualityRank(badges, f.Size)
		if qScore > acc.bestQScore {
			acc.bestQScore = qScore
			acc.card.Badges = badges
			acc.card.PrimaryVideoPath = f.RemotePath
		}
		if hasUHDOrHDR(badges) {
			acc.card.IsUHDHDR = true
		}
		if f.Modified > acc.card.LatestModified {
			acc.card.LatestModified = f.Modified
		}
		if prog.UpdatedAt > acc.card.LastPlayedAt {
			acc.card.LastPlayedAt = prog.UpdatedAt
		}
		if acc.card.SidecarPoster == "" && sidecarImg != "" {
			acc.card.SidecarPoster = sidecarImg
		}
		if acc.card.ThumbURL == "" && f.Thumb != "" {
			acc.card.ThumbURL = f.Thumb
		}
		acc.card.AllRemotePaths = append(acc.card.AllRemotePaths, f.RemotePath)

		epTitle := stem
		if cardKind != "movie" && episodeNum > 0 {
			epTitle = fmt.Sprintf("第 %d 集", episodeNum)
		} else if cardKind == "movie" {
			epTitle = acc.card.Title
		}

		epItem := CinemaEpisodeItem{
			RemotePath:     f.RemotePath,
			DirPath:        f.DirPath,
			Name:           f.Name,
			Size:           f.Size,
			Modified:       f.Modified,
			Sign:           f.Sign,
			SeasonNum:      seasonNum,
			EpisodeNum:     episodeNum,
			Title:          epTitle,
			SidecarImgPath: sidecarImg,
			ThumbURL:       f.Thumb,
			Badges:         badges,
			PositionSec:    prog.PositionSec,
			DurationSec:    prog.DurationSec,
			ProgressPct:    pct,
			RemainingMin:   remMin,
			Watched:        watched,
			InProgress:     inProg,
			UpdatedAt:      prog.UpdatedAt,
			VersionLabel:   formatVersionLabel(badges, f.Size),
			LocalSubtitles: matchedSubs,
		}

		if cardKind == "movie" {
			acc.versions = append(acc.versions, epItem)
		} else {
			acc.seasonMap[seasonNum] = append(acc.seasonMap[seasonNum], epItem)
		}
	}

	// Finalize every aggregated Card (seasons, episode order, NextUp, multi-version sorting, Continue Watching)
	for key, acc := range accMap {
		c := acc.card
		favKey := db.NormalizePath("/series/" + key)
		isFav := favMap[favKey]
		if !isFav {
			for _, rp := range c.AllRemotePaths {
				if favMap[rp] {
					isFav = true
					break
				}
			}
		}
		c.Favorite = isFav

		if c.Kind == "movie" {
			sort.Slice(acc.versions, func(i, j int) bool {
				return qualityRank(acc.versions[i].Badges, acc.versions[i].Size) > qualityRank(acc.versions[j].Badges, acc.versions[j].Size)
			})
			c.Versions = acc.versions
			c.VersionsCount = len(acc.versions)
			c.EpisodesCount = len(acc.versions)
			if len(acc.versions) > 0 {
				// Pick most recently played version for NextUp, else best quality version
				best := acc.versions[0]
				allWatched := false
				for _, v := range acc.versions {
					if v.Watched {
						allWatched = true
					}
					if v.InProgress && v.UpdatedAt >= best.UpdatedAt {
						best = v
					}
				}
				c.Watched = allWatched
				if !allWatched {
					c.UnwatchedCount = 1
				}
				bestCopy := best
				c.NextUp = &bestCopy
				if best.InProgress {
					sub := fmt.Sprintf("剩余 %d 分钟", best.RemainingMin)
					if best.RemainingMin <= 0 {
						sub = fmt.Sprintf("已看 %d%%", best.ProgressPct)
					}
					lib.ContinueWatching = append(lib.ContinueWatching, CinemaContinueItem{
						SeriesKey:      c.SeriesKey,
						Kind:           c.Kind,
						Title:          c.Title,
						Subtitle:       sub,
						RemotePath:     best.RemotePath,
						Name:           best.Name,
						Sign:           best.Sign,
						Size:           best.Size,
						BackdropURL:    c.BackdropURL,
						PosterURL:      c.PosterURL,
						SidecarImgPath: c.SidecarPoster,
						ThumbURL:       best.ThumbURL,
						LogoURL:        c.LogoURL,
						Rating:         c.Rating,
						Year:           c.Year,
						Overview:       c.Overview,
						Badges:         best.Badges,
						PositionSec:    best.PositionSec,
						DurationSec:    best.DurationSec,
						ProgressPct:    best.ProgressPct,
						RemainingMin:   best.RemainingMin,
						UpdatedAt:      best.UpdatedAt,
					})
				}
			}
			lib.Movies = append(lib.Movies, *c)
		} else {
			// TV & Anime: sort seasons ascending (putting Season 0 specials at the end)
			var seasonNums []int
			for sn := range acc.seasonMap {
				seasonNums = append(seasonNums, sn)
			}
			sort.Slice(seasonNums, func(i, j int) bool {
				if seasonNums[i] == 0 {
					return false
				}
				if seasonNums[j] == 0 {
					return true
				}
				return seasonNums[i] < seasonNums[j]
			})

			var flatEps []CinemaEpisodeItem
			totalEps := 0
			totalUnwatched := 0
			var latestInProg *CinemaEpisodeItem
			lastWatchedIdx := -1

			for _, sn := range seasonNums {
				eps := acc.seasonMap[sn]
				sort.Slice(eps, func(i, j int) bool {
					if eps[i].EpisodeNum != eps[j].EpisodeNum {
						return eps[i].EpisodeNum < eps[j].EpisodeNum
					}
					return eps[i].Name < eps[j].Name
				})
				unw := 0
				for i := range eps {
					if !eps[i].Watched {
						unw++
					}
					if eps[i].InProgress {
						if latestInProg == nil || eps[i].UpdatedAt > latestInProg.UpdatedAt {
							cp := eps[i]
							latestInProg = &cp
						}
					}
					if eps[i].Watched {
						lastWatchedIdx = len(flatEps)
					}
					flatEps = append(flatEps, eps[i])
				}
				lbl := fmt.Sprintf("第 %d 季", sn)
				if sn == 0 {
					lbl = "特别篇"
				}
				c.Seasons = append(c.Seasons, CinemaSeasonGroup{
					SeasonNum:      sn,
					Label:          lbl,
					EpisodesCount:  len(eps),
					UnwatchedCount: unw,
					Episodes:       eps,
				})
				totalEps += len(eps)
				totalUnwatched += unw
			}

			c.SeasonsCount = len(c.Seasons)
			c.EpisodesCount = totalEps
			c.UnwatchedCount = totalUnwatched
			c.Watched = totalEps > 0 && totalUnwatched == 0

			// Compute Infuse-style NextUp episode
			if latestInProg != nil {
				c.NextUp = latestInProg
			} else if lastWatchedIdx >= 0 && lastWatchedIdx+1 < len(flatEps) {
				cp := flatEps[lastWatchedIdx+1]
				c.NextUp = &cp
			} else if len(flatEps) > 0 {
				// First unwatched episode, or episode 1
				picked := flatEps[0]
				for _, ep := range flatEps {
					if !ep.Watched {
						picked = ep
						break
					}
				}
				cp := picked
				c.NextUp = &cp
			}

			// If an episode is in progress, enrich its still URL from cinema_episodes_meta for the Continue Watching shelf!
			if latestInProg != nil {
				stillURL := ""
				epTitle := latestInProg.Title
				if epMetas, err := s.Store.ListEpisodesMeta(ctx, c.SeriesKey); err == nil {
					for _, em := range epMetas {
						if em.SeasonNum == latestInProg.SeasonNum && em.EpisodeNum == latestInProg.EpisodeNum {
							stillURL = em.StillURL
							if em.Title != "" {
								epTitle = em.Title
							}
							break
						}
					}
				}
				code := formatEpisodeCode(latestInProg.SeasonNum, latestInProg.EpisodeNum)
				sub := code
				if latestInProg.RemainingMin > 0 {
					sub = fmt.Sprintf("%s · 剩余 %d 分钟", code, latestInProg.RemainingMin)
				} else if latestInProg.ProgressPct > 0 {
					sub = fmt.Sprintf("%s · 已看 %d%%", code, latestInProg.ProgressPct)
				}
				_ = epTitle
				lib.ContinueWatching = append(lib.ContinueWatching, CinemaContinueItem{
					SeriesKey:      c.SeriesKey,
					Kind:           c.Kind,
					Title:          c.Title,
					Subtitle:       sub,
					EpisodeLabel:   code,
					RemotePath:     latestInProg.RemotePath,
					Name:           latestInProg.Name,
					Sign:           latestInProg.Sign,
					Size:           latestInProg.Size,
					StillURL:       stillURL,
					BackdropURL:    c.BackdropURL,
					PosterURL:      c.PosterURL,
					SidecarImgPath: c.SidecarPoster,
					ThumbURL:       latestInProg.ThumbURL,
					LogoURL:        c.LogoURL,
					Rating:         c.Rating,
					Year:           c.Year,
					Overview:       c.Overview,
					Badges:         latestInProg.Badges,
					PositionSec:    latestInProg.PositionSec,
					DurationSec:    latestInProg.DurationSec,
					ProgressPct:    latestInProg.ProgressPct,
					RemainingMin:   latestInProg.RemainingMin,
					UpdatedAt:      latestInProg.UpdatedAt,
				})
			}

			if c.Kind == "anime" {
				lib.Anime = append(lib.Anime, *c)
			} else {
				lib.Shows = append(lib.Shows, *c)
			}
		}

		lib.CardsByKey[key] = c
		if c.Favorite {
			lib.Favorites = append(lib.Favorites, *c)
		}
		if c.IsUHDHDR {
			lib.UHDHDR = append(lib.UHDHDR, *c)
		}
		if c.Rating != nil && *c.Rating >= 7.0 {
			lib.TopRated = append(lib.TopRated, *c)
		}
	}

	// Sort shelves consistently
	sort.Slice(lib.ContinueWatching, func(i, j int) bool {
		return lib.ContinueWatching[i].UpdatedAt > lib.ContinueWatching[j].UpdatedAt
	})
	if len(lib.ContinueWatching) > 24 {
		lib.ContinueWatching = lib.ContinueWatching[:24]
	}

	sortCardsDefault := func(cards []CinemaCard) {
		sort.Slice(cards, func(i, j int) bool {
			if cards[i].LatestModified != cards[j].LatestModified {
				return cards[i].LatestModified > cards[j].LatestModified
			}
			return cards[i].Title < cards[j].Title
		})
	}
	sortCardsDefault(lib.Shows)
	sortCardsDefault(lib.Movies)
	sortCardsDefault(lib.Anime)
	sortCardsDefault(lib.Personal)
	sortCardsDefault(lib.Favorites)

	sortByRating := func(cards []CinemaCard) {
		sort.Slice(cards, func(i, j int) bool {
			ri, rj := 0.0, 0.0
			if cards[i].Rating != nil {
				ri = *cards[i].Rating
			}
			if cards[j].Rating != nil {
				rj = *cards[j].Rating
			}
			if ri != rj {
				return ri > rj
			}
			return cards[i].LatestModified > cards[j].LatestModified
		})
	}
	sortByRating(lib.UHDHDR)
	sortByRating(lib.TopRated)
	if len(lib.TopRated) > 20 {
		lib.TopRated = lib.TopRated[:20]
	}

	// Curate Hero Carousel (up to 7 items: prefer active Continue Watching first, then rich backdrop titles!)
	heroSeen := map[string]bool{}
	var heroPool []CinemaCard
	for _, cw := range lib.ContinueWatching {
		if card, ok := lib.CardsByKey[cw.SeriesKey]; ok && card.Kind != "video_personal" && !heroSeen[card.SeriesKey] {
			heroSeen[card.SeriesKey] = true
			heroPool = append(heroPool, *card)
			if len(heroPool) >= 2 {
				break
			}
		}
	}
	var allCatalog []CinemaCard
	allCatalog = append(allCatalog, lib.Shows...)
	allCatalog = append(allCatalog, lib.Movies...)
	allCatalog = append(allCatalog, lib.Anime...)
	sort.Slice(allCatalog, func(i, j int) bool {
		score := func(c CinemaCard) float64 {
			sc := 0.0
			if c.BackdropURL != "" {
				sc += 40
			}
			if c.LogoURL != "" {
				sc += 20
			}
			if c.PosterURL != "" {
				sc += 10
			}
			if c.Rating != nil {
				sc += *c.Rating * 3
			}
			if c.IsUHDHDR {
				sc += 5
			}
			return sc
		}
		si, sj := score(allCatalog[i]), score(allCatalog[j])
		if si != sj {
			return si > sj
		}
		return allCatalog[i].LatestModified > allCatalog[j].LatestModified
	})
	for _, c := range allCatalog {
		if heroSeen[c.SeriesKey] {
			continue
		}
		heroSeen[c.SeriesKey] = true
		heroPool = append(heroPool, c)
		if len(heroPool) >= 7 {
			break
		}
	}
	lib.Hero = heroPool

	return lib, nil
}

// stripHeavyFieldsForHome keeps the Home payload crisp and fast (<100KB even for 200+ shows).
func compactCardForHome(c CinemaCard) CinemaCard {
	c.Seasons = nil
	c.Cast = nil
	c.Versions = nil
	c.AllRemotePaths = nil
	return c
}

func compactCards(in []CinemaCard) []CinemaCard {
	out := make([]CinemaCard, len(in))
	for i, c := range in {
		out[i] = compactCardForHome(c)
	}
	return out
}

func (s *Server) registerCinemaHub() {
	// 1. Unified Infuse/Tsukimi/视界 Cinema Hub Web App
	s.mux.HandleFunc("/v1/cinema-ui", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Header().Set("Referrer-Policy", "no-referrer")
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Content-Security-Policy", "default-src 'self'; img-src 'self' data: blob: https: http:; connect-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'")
		_, _ = w.Write(cinemaPage)
	})

	// 2. Disk-Cached Image Proxy for TMDB & Bangumi artwork (fast 60fps scrolling + system proxy support!)
	s.mux.HandleFunc("/v1/cinema/img", func(w http.ResponseWriter, r *http.Request) {
		if !s.cinemaImgAuthorized(r) {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		rawURL := strings.TrimSpace(r.URL.Query().Get("url"))
		parsed, err := url.Parse(rawURL)
		if err != nil || (parsed.Scheme != "https" && parsed.Scheme != "http") || parsed.Hostname() == "" {
			http.Error(w, "invalid url", http.StatusBadRequest)
			return
		}
		host := strings.ToLower(parsed.Hostname())
		allowed := host == "image.tmdb.org" || host == "lain.bgm.tv" || host == "bgm.tv" ||
			strings.HasSuffix(host, ".tmdb.org") || strings.HasSuffix(host, ".bgm.tv") ||
			host == "doubanio.com" || strings.HasSuffix(host, ".doubanio.com") ||
			host == "m.media-amazon.com" || strings.HasSuffix(host, ".media-amazon.com")
		if !allowed {
			if cfg, err := s.Store.GetCinemaSettings(r.Context()); err == nil {
				if customImg, err := url.Parse(cfg.TmdbImageBase); err == nil && strings.EqualFold(customImg.Hostname(), host) {
					allowed = true
				}
			}
		}
		if !allowed {
			http.Error(w, "image host not allowed", http.StatusForbidden)
			return
		}

		cacheDir := filepath.Join(s.Store.DataDir(), "cinema-img-cache")
		sum := sha256.Sum256([]byte(rawURL))
		cacheFile := filepath.Join(cacheDir, hex.EncodeToString(sum[:])+".img")
		if data, err := os.ReadFile(cacheFile); err == nil && len(data) > 0 {
			w.Header().Set("Content-Type", http.DetectContentType(data))
			w.Header().Set("Cache-Control", "public, max-age=604800")
			_, _ = w.Write(data)
			return
		}

		req, err := http.NewRequestWithContext(r.Context(), http.MethodGet, rawURL, nil)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		req.Header.Set("User-Agent", photosBrowserUA)
		if host == "doubanio.com" || strings.HasSuffix(host, ".doubanio.com") {
			req.Header.Set("Referer", "https://movie.douban.com/")
		}
		resp, err := cinemaImgHTTP.Do(req)
		if err != nil || resp.StatusCode != http.StatusOK {
			if resp != nil {
				resp.Body.Close()
			}
			http.Error(w, "upstream image unavailable", http.StatusBadGateway)
			return
		}
		defer resp.Body.Close()
		data, err := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
		if err != nil || len(data) == 0 {
			http.Error(w, "empty image", http.StatusBadGateway)
			return
		}
		_ = os.MkdirAll(cacheDir, 0o755)
		tmp := cacheFile + ".tmp"
		if os.WriteFile(tmp, data, 0o644) == nil {
			_ = os.Rename(tmp, cacheFile)
		}
		ct := resp.Header.Get("Content-Type")
		if !strings.HasPrefix(ct, "image/") {
			ct = http.DetectContentType(data)
		}
		w.Header().Set("Content-Type", ct)
		w.Header().Set("Cache-Control", "public, max-age=604800")
		_, _ = w.Write(data)
	})

	// 3. Disk-Cached Proxy for OpenList Sidecar Posters/Thumbs (self-shot videos & local posters!)
	s.mux.HandleFunc("/v1/cinema/openlist-img", func(w http.ResponseWriter, r *http.Request) {
		if !s.cinemaImgAuthorized(r) {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		siteID := strings.TrimSpace(r.URL.Query().Get("site_id"))
		remotePath := db.NormalizePath(r.URL.Query().Get("path"))
		if remotePath == "/" {
			http.Error(w, "missing path", http.StatusBadRequest)
			return
		}

		cacheDir := filepath.Join(s.Store.DataDir(), "cinema-img-cache")
		sum := sha256.Sum256([]byte("ol|" + siteID + "|" + remotePath))
		cacheFile := filepath.Join(cacheDir, hex.EncodeToString(sum[:])+".img")
		if data, err := os.ReadFile(cacheFile); err == nil && len(data) > 0 {
			w.Header().Set("Content-Type", http.DetectContentType(data))
			w.Header().Set("Cache-Control", "public, max-age=86400")
			_, _ = w.Write(data)
			return
		}

		olURL, olTok := s.resolveOpenListSession(siteID, "", "")
		if olURL == "" {
			http.Error(w, "no active openlist session", http.StatusServiceUnavailable)
			return
		}

		// Try /api/fs/get to obtain signed raw_url (works on Quark/115/Aliyun/Crypt!)
		targetURL := ""
		payload, _ := json.Marshal(map[string]any{"path": remotePath, "password": ""})
		if req, err := http.NewRequestWithContext(r.Context(), http.MethodPost, olURL+"/api/fs/get", bytes.NewReader(payload)); err == nil {
			req.Header.Set("Content-Type", "application/json")
			if olTok != "" {
				req.Header.Set("Authorization", olTok)
			}
			if resp, err := cinemaImgHTTP.Do(req); err == nil {
				body, _ := io.ReadAll(io.LimitReader(resp.Body, 512*1024))
				resp.Body.Close()
				var parsed struct {
					Code int `json:"code"`
					Data struct {
						RawURL string `json:"raw_url"`
						Thumb  string `json:"thumb"`
					} `json:"data"`
				}
				if json.Unmarshal(body, &parsed) == nil && parsed.Code == 200 {
					if parsed.Data.RawURL != "" {
						targetURL = parsed.Data.RawURL
					} else if parsed.Data.Thumb != "" {
						targetURL = parsed.Data.Thumb
					}
				}
			}
		}
		if targetURL == "" {
			// Fallback to direct /d/<escaped-path>
			segs := strings.Split(strings.TrimPrefix(remotePath, "/"), "/")
			for i, seg := range segs {
				segs[i] = url.PathEscape(seg)
			}
			targetURL = olURL + "/d/" + strings.Join(segs, "/")
		}

		imgReq, err := http.NewRequestWithContext(r.Context(), http.MethodGet, targetURL, nil)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		if olTok != "" && strings.HasPrefix(targetURL, olURL) {
			imgReq.Header.Set("Authorization", olTok)
		}
		resp, err := cinemaImgHTTP.Do(imgReq)
		if err != nil || resp.StatusCode < 200 || resp.StatusCode >= 300 {
			if resp != nil {
				resp.Body.Close()
			}
			http.Error(w, "openlist image unavailable", http.StatusBadGateway)
			return
		}
		defer resp.Body.Close()
		data, err := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
		if err != nil || len(data) == 0 {
			http.Error(w, "empty openlist image", http.StatusBadGateway)
			return
		}
		_ = os.MkdirAll(cacheDir, 0o755)
		tmp := cacheFile + ".tmp"
		if os.WriteFile(tmp, data, 0o644) == nil {
			_ = os.Rename(tmp, cacheFile)
		}
		w.Header().Set("Content-Type", http.DetectContentType(data))
		w.Header().Set("Cache-Control", "public, max-age=86400")
		_, _ = w.Write(data)
	})

	// 4. Native Client Bootstrap: seamlessly migrates site session, scopes, TMDB config & indexed files!
	s.mux.HandleFunc("/v1/cinema/bootstrap", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		var req struct {
			SiteID        string                `json:"site_id"`
			OpenListURL   string                `json:"openlist_url"`
			OpenListToken string                `json:"openlist_token"`
			Scopes        []db.LibraryScope     `json:"scopes,omitempty"`
			ScraperConfig *db.CinemaSettingsRow `json:"scraper_config,omitempty"`
			Files         []db.IndexedFile      `json:"files,omitempty"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 32<<20)).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		if strings.TrimSpace(req.SiteID) == "" {
			req.SiteID = "local-openlist"
		}
		s.setOpenListSession(req.SiteID, req.OpenListURL, req.OpenListToken)

		ctx := r.Context()
		// Merge missing scopes (never clobber scopes already configured in engine-go)
		existingScopes, _ := s.Store.ListScopes(ctx, req.SiteID, "")
		existingKey := map[string]bool{}
		for _, es := range existingScopes {
			existingKey[strings.ToLower(es.Kind)+"|"+db.NormalizePath(es.RootPath)] = true
		}
		addedScopes := 0
		for _, sc := range req.Scopes {
			if !isCinemaScopeKind(sc.Kind) || strings.TrimSpace(sc.RootPath) == "" {
				continue
			}
			rp := db.NormalizePath(sc.RootPath)
			k := strings.ToLower(sc.Kind) + "|" + rp
			if existingKey[k] {
				continue
			}
			sc.SiteID = req.SiteID
			sc.RootPath = rp
			if strings.TrimSpace(sc.ScopeID) == "" {
				sc.ScopeID = deterministicScopeID(req.SiteID, sc.Kind, rp)
			}
			if strings.TrimSpace(sc.Label) == "" {
				sc.Label = path.Base(rp)
				if sc.Label == "/" || sc.Label == "." {
					sc.Label = "根目录"
				}
			}
			if strings.TrimSpace(sc.ScrapeProvider) == "" {
				switch sc.Kind {
				case "anime":
					sc.ScrapeProvider = "bangumi"
				case "movie", "tv":
					sc.ScrapeProvider = "tmdb"
				default:
					sc.ScrapeProvider = "local"
				}
			}
			if s.Store.UpsertScope(ctx, sc) == nil {
				existingKey[k] = true
				addedScopes++
			}
		}

		// Merge non-empty scraper config ONLY if engine-go doesn't already have a key (or if explicitly passed)
		if req.ScraperConfig != nil && strings.TrimSpace(req.ScraperConfig.TmdbAPIKey) != "" {
			cur, _ := s.Store.GetCinemaSettings(ctx)
			if strings.TrimSpace(cur.TmdbAPIKey) == "" {
				_ = s.Store.SaveCinemaSettings(ctx, *req.ScraperConfig)
			}
		}

		if len(req.Files) > 0 {
			for i := range req.Files {
				req.Files[i].SiteID = req.SiteID
			}
			_ = s.Store.UpsertIndexedFiles(ctx, req.Files)
		}

		finalScopes, _ := s.Store.ListScopes(ctx, req.SiteID, "")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":           true,
			"site_id":      req.SiteID,
			"scopes_count": len(finalScopes),
			"added_scopes": addedScopes,
			"files_pushed": len(req.Files),
		})
	})

	// 5. Built-in Live OpenList Folder Picker (`/v1/cinema/openlist/ls`)
	s.mux.HandleFunc("/v1/cinema/openlist/ls", func(w http.ResponseWriter, r *http.Request) {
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
		entries, err := renamer.NewOpenListClient(olURL, olTok).ListDir(r.Context(), dir)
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
		var dirs []dirRow
		fileCount := 0
		for _, e := range entries {
			if e.IsDir {
				dirs = append(dirs, dirRow{
					Name:     e.Name,
					Path:     db.NormalizePath(path.Join(dir, e.Name)),
					IsDir:    true,
					Size:     e.Size,
					Modified: e.Modified,
				})
			} else if renamer.IsVideoFile(e.Name) {
				fileCount++
			}
		}
		sort.Slice(dirs, func(i, j int) bool { return strings.ToLower(dirs[i].Name) < strings.ToLower(dirs[j].Name) })
		_ = json.NewEncoder(w).Encode(map[string]any{
			"dir_path":    dir,
			"dirs":        dirs,
			"video_count": fileCount,
		})
	})

	// 6. Add / Refresh / Delete Scope & Walk OpenList Tree into engine-go index
	s.mux.HandleFunc("/v1/cinema/sync-scope", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		var req struct {
			SiteID        string `json:"site_id"`
			ScopeID       string `json:"scope_id,omitempty"`
			RootPath      string `json:"root_path"`
			Kind          string `json:"kind"` // movie | tv | anime | video_personal
			Label         string `json:"label,omitempty"`
			WritebackNfo  *bool  `json:"writeback_nfo,omitempty"`
			AutoRename    *bool  `json:"auto_rename,omitempty"`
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

		// Allow refreshing ALL scopes when root_path is empty
		var targets []db.LibraryScope
		if strings.TrimSpace(req.RootPath) != "" && isCinemaScopeKind(req.Kind) {
			rp := db.NormalizePath(req.RootPath)
			lbl := strings.TrimSpace(req.Label)
			if lbl == "" {
				lbl = path.Base(rp)
				if lbl == "/" || lbl == "." {
					lbl = "根目录"
				}
			}
			wb := true
			if req.WritebackNfo != nil {
				wb = *req.WritebackNfo
			}
			prov := "tmdb"
			if req.Kind == "anime" {
				prov = "bangumi"
			} else if req.Kind == "video_personal" {
				prov = "local"
				wb = false
			}
			sc := db.LibraryScope{
				ScopeID:        req.ScopeID,
				SiteID:         req.SiteID,
				RootPath:       rp,
				Kind:           req.Kind,
				ScrapeProvider: prov,
				WritebackNfo:   wb,
				Label:          lbl,
			}
			if strings.TrimSpace(sc.ScopeID) == "" {
				sc.ScopeID = deterministicScopeID(req.SiteID, sc.Kind, rp)
			}
			if err := s.localLibrary().UpsertScope(ctx, sc); err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			targets = []db.LibraryScope{sc}
		} else {
			all, _ := s.Store.ListScopes(ctx, req.SiteID, "")
			for _, sc := range all {
				if isCinemaScopeKind(sc.Kind) {
					targets = append(targets, sc)
				}
			}
		}

		olURL, olTok := s.resolveOpenListSession(req.SiteID, req.OpenListURL, req.OpenListToken)
		if olURL == "" {
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok":            true,
				"indexed_files": 0,
				"warning":       "目录已保存，但当前未检测到在线 OpenList 会话，无法立即扫描远端目录",
			})
			return
		}
		ol := renamer.NewOpenListClient(olURL, olTok)
		ol.HTTP = photosDirectHTTP
		totalIndexed := 0
		dirsVisited := 0
		totalRenamed := 0
		totalHydrated := 0
		affectedDirSet := map[string]bool{}
		isExplicitNewScope := strings.TrimSpace(req.RootPath) != "" && isCinemaScopeKind(req.Kind)

		// Default: automatically run smart standardized renaming when adding a new Movie/TV/Anime scope!
		// Self-shot (`video_personal`) is STRICTLY protected and NEVER renamed.
		shouldAutoRename := false
		if req.AutoRename != nil {
			shouldAutoRename = *req.AutoRename
		} else if isExplicitNewScope && req.Kind != "video_personal" {
			shouldAutoRename = true
		}

		var autoRenamerScraper *scraper.Scraper
		if shouldAutoRename {
			cfg := s.effectiveScraperConfig(ctx, "", "", "", "")
			autoRenamerScraper = scraper.New(cfg)
		}

		for _, sc := range targets {
			// Step A: Smart auto-standardize rename (files + source/season folders!) BEFORE indexing
			// Works with TMDB (when key set) + free Douban / IMDb / Bangumi (zero API key needed!)
			// Self-shot (`video_personal`) is NEVER touched!
			if shouldAutoRename && sc.Kind != "video_personal" {
				if plan, pErr := renamer.PlanDirectoryRenames(ctx, ol, autoRenamerScraper, sc.RootPath, sc.Kind, true); pErr == nil && len(plan) > 0 {
					res := renamer.ApplyPlan(ctx, ol, plan)
					totalRenamed += res.Renamed
					if res.Renamed > 0 {
						for _, it := range plan {
							if !it.IsDir && it.OldPath != "" && it.NewPath != "" && it.OldPath != it.NewPath {
								_ = s.Store.MigrateRenamedPath(ctx, req.SiteID, it.OldPath, it.NewPath, it.NewName)
								affectedDirSet[db.NormalizePath(it.DirPath)] = true
							}
						}
						for _, dirPair := range res.RenamedDirs {
							oldD := db.NormalizePath(dirPair[0])
							newD := db.NormalizePath(dirPair[1])
							_ = s.Store.MigrateRenamedDirPrefix(ctx, req.SiteID, oldD, newD)
							affectedDirSet[db.NormalizePath(path.Dir(oldD))] = true
							affectedDirSet[newD] = true
							if strings.EqualFold(sc.RootPath, oldD) {
								sc.RootPath = newD
								sc.Label = path.Base(newD)
							} else if strings.HasPrefix(strings.ToLower(sc.RootPath), strings.ToLower(oldD)+"/") {
								sc.RootPath = newD + sc.RootPath[len(oldD):]
							}
						}
						s.logDiag("INFO", "CinemaAutoRename", fmt.Sprintf("scope=%s renamed=%d dirs=%d failed=%d", sc.RootPath, res.Renamed, len(res.RenamedDirs), res.Failed))
					}
				}
			}

			// Step B: Walk OpenList tree (up to 200 dirs, depth 5) and replace each visited directory cleanly (zero ghost files!)
			type task struct {
				dir   string
				depth int
			}
			queue := []task{{dir: db.NormalizePath(sc.RootPath), depth: 0}}
			scopeDirs := 0
			for len(queue) > 0 && scopeDirs < 200 {
				cur := queue[0]
				queue = queue[1:]
				scopeDirs++
				dirsVisited++

				entries, err := ol.ListDir(ctx, cur.dir)
				if err != nil {
					continue
				}
				var dirBatch []db.IndexedFile
				for _, e := range entries {
					full := db.NormalizePath(path.Join(cur.dir, e.Name))
					if e.IsDir {
						if cur.depth < 5 && !strings.HasPrefix(e.Name, ".") && !strings.HasPrefix(e.Name, "@") {
							queue = append(queue, task{dir: full, depth: cur.depth + 1})
						}
						continue
					}
					ext := strings.ToLower(path.Ext(e.Name))
					if !renamer.IsVideoFile(e.Name) && !isImageExt(ext) && !isSubtitleExt(ext) && ext != ".nfo" {
						continue
					}
					var modSec float64
					if t, err := time.Parse(time.RFC3339, e.Modified); err == nil {
						modSec = float64(t.Unix())
					} else if t, err := time.Parse("2006-01-02T15:04:05Z", e.Modified); err == nil {
						modSec = float64(t.Unix())
					}
					dirBatch = append(dirBatch, db.IndexedFile{
						SiteID:     req.SiteID,
						DirPath:    cur.dir,
						RemotePath: full,
						Name:       e.Name,
						IsDir:      false,
						Size:       e.Size,
						Modified:   modSec,
						Sign:       e.Sign,
						Thumb:      e.Thumb,
						FileType:   e.Type,
						CanWrite:   true,
					})
				}
				// This is a filtered scan. Never evict music, books or subdirectories.
				if err := s.Store.UpsertIndexedFiles(ctx, dirBatch); err == nil {
					totalIndexed += len(dirBatch)
				}
			}

			// Step C: Hydrate existing cloud tvshow.nfo / <movie>.nfo / <episode>.nfo (zero TMDB calls across devices!)
			totalHydrated += s.hydrateCloudNFOs(ctx, req.SiteID, sc, ol)
		}

		affectedDirs := make([]string, 0, len(affectedDirSet))
		for d := range affectedDirSet {
			affectedDirs = append(affectedDirs, d)
		}
		sort.Strings(affectedDirs)

		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":            true,
			"scopes_synced": len(targets),
			"dirs_visited":  dirsVisited,
			"indexed_files": totalIndexed,
			"renamed_count": totalRenamed,
			"hydrated_nfos": totalHydrated,
			"affected_dirs": affectedDirs,
		})
	})

	// 7. Curated Home & Poster Wall Payload (Series collapsed into 1 poster card!)
	s.mux.HandleFunc("/v1/cinema/home", func(w http.ResponseWriter, r *http.Request) {
		siteID := strings.TrimSpace(r.URL.Query().Get("site_id"))
		lib, err := s.buildCinemaLibrary(r.Context(), siteID)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		scopes := lib.Scopes
		if scopes == nil {
			scopes = []db.LibraryScope{}
		}
		cw := lib.ContinueWatching
		if cw == nil {
			cw = []CinemaContinueItem{}
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"site_id":           lib.SiteID,
			"scopes":            scopes,
			"hero":              compactCards(lib.Hero),
			"continue_watching": cw,
			"uhd_hdr":           compactCards(lib.UHDHDR),
			"top_rated":         compactCards(lib.TopRated),
			"shows":             compactCards(lib.Shows),
			"movies":            compactCards(lib.Movies),
			"anime":             compactCards(lib.Anime),
			"personal":          compactCards(lib.Personal),
			"favorites":         compactCards(lib.Favorites),
			"stats": map[string]any{
				"total_series":    len(lib.Shows),
				"total_movies":    len(lib.Movies),
				"total_anime":     len(lib.Anime),
				"total_personal":  len(lib.Personal),
				"total_files":     lib.TotalFiles,
				"scopes_count":    len(lib.Scopes),
				"tmdb_configured": lib.TmdbConfigured,
			},
		})
	})

	// 8. Full Infuse / Tsukimi Series & Movie Detail Payload (ClearLogo + Season Tabs + 16:9 Stills + Cast & Crew!)
	s.mux.HandleFunc("/v1/cinema/detail", func(w http.ResponseWriter, r *http.Request) {
		siteID := strings.TrimSpace(r.URL.Query().Get("site_id"))
		seriesKey := strings.TrimSpace(r.URL.Query().Get("series_key"))
		if seriesKey == "" {
			http.Error(w, "missing series_key", http.StatusBadRequest)
			return
		}
		lib, err := s.buildCinemaLibrary(r.Context(), siteID)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		card, ok := lib.CardsByKey[seriesKey]
		if !ok {
			if rootDir := db.NormalizePath(r.URL.Query().Get("root_dir")); rootDir != "/" {
				for _, c := range lib.CardsByKey {
					if strings.EqualFold(db.NormalizePath(c.RootDir), rootDir) {
						card = c
						ok = true
						break
					}
				}
			}
		}
		if !ok {
			http.Error(w, "series not found", http.StatusNotFound)
			return
		}

		// Merge per-episode TMDB/Bangumi stills, Chinese episode names, overviews, air dates & runtimes
		if len(card.Seasons) > 0 {
			epMetas, _ := s.Store.ListEpisodesMeta(r.Context(), card.SeriesKey)
			metaLookup := map[[2]int]db.CinemaEpisodeMeta{}
			for _, em := range epMetas {
				metaLookup[[2]int{em.SeasonNum, em.EpisodeNum}] = em
			}
			for si := range card.Seasons {
				for ei := range card.Seasons[si].Episodes {
					ep := &card.Seasons[si].Episodes[ei]
					if em, found := metaLookup[[2]int{ep.SeasonNum, ep.EpisodeNum}]; found {
						if strings.TrimSpace(em.Title) != "" {
							ep.Title = em.Title
						}
						if strings.TrimSpace(em.Overview) != "" {
							ep.Overview = em.Overview
						}
						if strings.TrimSpace(em.StillURL) != "" {
							ep.StillURL = em.StillURL
						}
						if strings.TrimSpace(em.AirDate) != "" {
							ep.AirDate = em.AirDate
						}
						if em.RuntimeMin > 0 {
							ep.RuntimeMin = em.RuntimeMin
						}
						if em.Rating != nil {
							ep.Rating = em.Rating
						}
					}
					if card.NextUp != nil && card.NextUp.RemotePath == ep.RemotePath {
						cp := *ep
						card.NextUp = &cp
					}
				}
			}
		}

		skipCfg, _ := s.Store.GetSkipConfig(r.Context(), card.RootDir)
		if skipCfg == nil {
			skipCfg = &db.SkipConfigRow{ScopeKey: db.NormalizePath(card.RootDir)}
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"detail":      card,
			"skip_config": skipCfg,
		})
	})

	// 9. Series-Deduplicated Rich Scraper (ClearLogo + Backdrop + Credits + Episode 16:9 Stills!)
	// Strictly skips `video_personal` self-shot scopes!
	s.mux.HandleFunc("/v1/cinema/scrape-rich", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		var req struct {
			SiteID        string `json:"site_id"`
			SeriesKey     string `json:"series_key,omitempty"`
			Force         bool   `json:"force,omitempty"`
			Writeback     *bool  `json:"writeback,omitempty"`
			TmdbAPIKey    string `json:"tmdb_api_key,omitempty"`
			TmdbAPIBase   string `json:"tmdb_api_base,omitempty"`
			TmdbImageBase string `json:"tmdb_image_base,omitempty"`
			BangumiBase   string `json:"bangumi_base,omitempty"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 128*1024)).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		if strings.TrimSpace(req.SiteID) == "" {
			req.SiteID = "local-openlist"
		}
		ctx := r.Context()
		cfg := s.effectiveScraperConfig(ctx, req.TmdbAPIKey, req.TmdbAPIBase, req.TmdbImageBase, req.BangumiBase)
		sc := scraper.New(cfg)
		savedCfg, _ := s.Store.GetCinemaSettings(ctx)
		allowWriteback := savedCfg.DefaultWriteback
		if req.Writeback != nil {
			allowWriteback = *req.Writeback
		}

		lib, err := s.buildCinemaLibrary(ctx, req.SiteID)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}

		var targets []*CinemaCard
		if strings.TrimSpace(req.SeriesKey) != "" {
			if c, ok := lib.CardsByKey[req.SeriesKey]; ok && c.Kind != "video_personal" {
				targets = append(targets, c)
			}
		} else {
			for _, c := range lib.CardsByKey {
				if c.Kind == "video_personal" {
					continue
				}
				// Skip already richly scraped OR cloud-NFO-hydrated series unless forced!
				hasPoster := c.PosterURL != "" || c.SidecarPoster != ""
				hasRich := c.BackdropURL != "" || c.SidecarBackdrop != "" || len(c.Cast) > 0 || c.Source == "cloud_nfo"
				if !req.Force && c.Source != "" && c.Source != "filename" && hasPoster && hasRich {
					continue
				}
				targets = append(targets, c)
			}
		}

		scrapedSeries := 0
		scrapedEpisodes := 0
		failedSeries := 0
		writebackFiles := 0
		affectedDirSet := map[string]bool{}
		var firstErr string
		olURL, olTok := s.resolveOpenListSession(req.SiteID, "", "")
		var ol *renamer.OpenListClient
		if allowWriteback && olURL != "" {
			ol = renamer.NewOpenListClient(olURL, olTok)
			ol.HTTP = photosDirectHTTP
		}

		for _, card := range targets {
			if card.ManualLocked && !req.Force && req.SeriesKey == "" {
				continue
			}
			var details *scraper.RichSeriesDetails
			var richEps []scraper.RichEpisodeDetails

			// Resolve external ID using MoviePilot/Filmly-grade SmartMatch:
			//   1. Explicit IDs (`tmdb-1061474`, `tt...`, `douban-...`, `bgm-...`) win immediately (100% accuracy!)
			//   2. Wildcard/censored query expansion (`x球大战` -> `星球大战`, `R 瑞克和莫D` -> `瑞克和莫蒂`)
			//   3. Multi-source scoring across TMDB + free Douban + free IMDb + free Bangumi (rejects low-confidence garbage!)
			tmdbID := 0
			bgmID := 0
			doubanID := 0
			var imdbFallback *scraper.MatchCandidate

			if card.TmdbID != nil && *card.TmdbID > 0 {
				tmdbID = *card.TmdbID
			} else if card.ExplicitIDs.TmdbID > 0 {
				tmdbID = card.ExplicitIDs.TmdbID
			}
			if card.BangumiID != nil && *card.BangumiID > 0 {
				bgmID = *card.BangumiID
			} else if card.ExplicitIDs.BangumiID > 0 {
				bgmID = card.ExplicitIDs.BangumiID
			}
			if card.ExplicitIDs.DoubanID > 0 {
				doubanID = card.ExplicitIDs.DoubanID
			}

			if tmdbID == 0 && bgmID == 0 && doubanID == 0 {
				q := strings.TrimSpace(card.SearchQueryHint)
				if q == "" {
					q = card.Title
				}
				altQ := strings.TrimSpace(card.AltTitleHint)
				if altQ == "" && card.RootDir != "" {
					dirTitle := renamer.CleanTitleFragment(path.Base(card.RootDir))
					if dirTitle != "" && !strings.EqualFold(dirTitle, q) {
						altQ = dirTitle
					}
				}
				best, _ := sc.SmartMatch(ctx, card.Kind, q, altQ, card.Year, card.ExplicitIDs)
				if best != nil {
					switch best.Source {
					case "tmdb":
						tmdbID = best.ExternalID
					case "bangumi":
						bgmID = best.ExternalID
					case "douban":
						doubanID = best.ExternalID
					case "imdb":
						cp := *best
						imdbFallback = &cp
					}
				}
			}

			if tmdbID > 0 && cfg.TmdbAPIKey != "" {
				var dErr error
				details, dErr = sc.FetchRichTMDBDetails(ctx, card.Kind, tmdbID)
				if dErr != nil && firstErr == "" {
					firstErr = dErr.Error()
				}
				if details != nil && card.Kind != "movie" {
					for _, sg := range card.Seasons {
						if eps, sErr := sc.FetchTMDBSeasonEpisodes(ctx, tmdbID, sg.SeasonNum); sErr == nil {
							richEps = append(richEps, eps...)
						}
					}
				}
			} else if bgmID > 0 {
				var dErr error
				details, richEps, dErr = sc.FetchRichBangumiDetails(ctx, bgmID)
				if dErr != nil && firstErr == "" {
					firstErr = dErr.Error()
				}
			} else if doubanID > 0 {
				var dErr error
				details, dErr = sc.FetchRichDoubanDetails(ctx, card.Kind, doubanID)
				if dErr != nil && firstErr == "" {
					firstErr = dErr.Error()
				}
			} else if imdbFallback != nil {
				details = &scraper.RichSeriesDetails{
					Kind:          card.Kind,
					Title:         imdbFallback.Title,
					OriginalTitle: imdbFallback.OriginalTitle,
					Year:          imdbFallback.Year,
					Overview:      imdbFallback.Overview,
					Rating:        imdbFallback.Rating,
					ImdbID:        imdbFallback.ImdbID,
					PosterURL:     imdbFallback.PosterURL,
					BackdropURL:   imdbFallback.BackdropURL,
					Source:        "imdb",
				}
			}

			if details == nil {
				failedSeries++
				continue
			}

			_, wbCount, wbDirs := s.persistRichSeries(ctx, req.SiteID, card, details, richEps, false, req.Force, ol)
			writebackFiles += wbCount
			for _, d := range wbDirs {
				affectedDirSet[d] = true
			}
			scrapedSeries++
			scrapedEpisodes += len(richEps)
		}

		affectedDirs := make([]string, 0, len(affectedDirSet))
		for d := range affectedDirSet {
			affectedDirs = append(affectedDirs, d)
		}
		sort.Strings(affectedDirs)

		diag := ""
		if scrapedSeries > 0 {
			if writebackFiles > 0 {
				diag = fmt.Sprintf("刮削完成：更新 %d 部影视（%d 集高清剧照，已自动回传 %d 个 NFO/海报至云盘原目录）", scrapedSeries, scrapedEpisodes, writebackFiles)
			} else {
				diag = fmt.Sprintf("刮削完成：更新 %d 部影视（含 %d 集高清剧照与演职员表）", scrapedSeries, scrapedEpisodes)
			}
		} else if len(targets) == 0 {
			diag = "所有电影/剧集均已就绪（已复用云盘 NFO 与海报，如需强制重刮请点「强制刷新」）"
		} else if firstErr != "" {
			diag = "刮削源请求异常：" + firstErr + "（免 Key 豆瓣/IMDb/Bangumi 与 TMDB 均已尝试，请检查网络或代理设置）"
		} else {
			diag = "已过滤低置信度错误匹配（防止误刮）；可在详情页点击「🎯 修正匹配」搜索 TMDB / 豆瓣 / Bangumi 手动绑定"
		}

		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":               true,
			"scraped_series":   scrapedSeries,
			"scraped_episodes": scrapedEpisodes,
			"failed_series":    failedSeries,
			"writeback_files":  writebackFiles,
			"affected_dirs":    affectedDirs,
			"skipped_personal": len(lib.Personal),
			"tmdb_configured":  strings.TrimSpace(cfg.TmdbAPIKey) != "",
			"diagnostic":       diag,
		})
	})

	// 10. Manual Fix Match for an Entire Series or Movie (fetches full ClearLogo + Seasons + Cast & locks!)
	s.mux.HandleFunc("/v1/cinema/fix-match-series", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		var req struct {
			SiteID           string `json:"site_id"`
			SeriesKey        string `json:"series_key"`
			RootDir          string `json:"root_dir,omitempty"`
			PrimaryVideoPath string `json:"primary_video_path,omitempty"`
			Kind             string `json:"kind"` // movie | tv | anime
			Source           string `json:"source"`
			TmdbID           int    `json:"tmdb_id"`
			BangumiID        int    `json:"bangumi_id"`
			DoubanID         int    `json:"douban_id"`
			ImdbID           string `json:"imdb_id"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64*1024)).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		if strings.TrimSpace(req.SiteID) == "" {
			req.SiteID = "local-openlist"
		}
		ctx := r.Context()
		lib, err := s.buildCinemaLibrary(ctx, req.SiteID)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		card, ok := lib.CardsByKey[req.SeriesKey]
		if !ok {
			// Fallback lookup by primary_video_path or root_dir so rapid retries or key switches NEVER 404!
			wantVideo := db.NormalizePath(req.PrimaryVideoPath)
			wantRoot := db.NormalizePath(req.RootDir)
			for _, c := range lib.CardsByKey {
				if wantVideo != "/" && strings.EqualFold(db.NormalizePath(c.PrimaryVideoPath), wantVideo) {
					card = c
					ok = true
					break
				}
				if wantRoot != "/" && strings.EqualFold(db.NormalizePath(c.RootDir), wantRoot) {
					card = c
					ok = true
					break
				}
			}
		}
		if !ok {
			http.Error(w, "series not found", http.StatusNotFound)
			return
		}
		cfg := s.effectiveScraperConfig(ctx, "", "", "", "")
		sc := scraper.New(cfg)
		kind := req.Kind
		if kind == "" {
			kind = card.Kind
		}

		var details *scraper.RichSeriesDetails
		var richEps []scraper.RichEpisodeDetails
		if req.TmdbID > 0 {
			details, err = sc.FetchRichTMDBDetails(ctx, kind, req.TmdbID)
			if err != nil {
				http.Error(w, "TMDB 拉取详情失败："+err.Error(), http.StatusBadGateway)
				return
			}
			if kind != "movie" {
				for _, sg := range card.Seasons {
					if eps, sErr := sc.FetchTMDBSeasonEpisodes(ctx, req.TmdbID, sg.SeasonNum); sErr == nil {
						richEps = append(richEps, eps...)
					}
				}
			}
		} else if req.BangumiID > 0 {
			details, richEps, err = sc.FetchRichBangumiDetails(ctx, req.BangumiID)
			if err != nil {
				http.Error(w, "Bangumi 拉取详情失败："+err.Error(), http.StatusBadGateway)
				return
			}
		} else if req.DoubanID > 0 {
			details, err = sc.FetchRichDoubanDetails(ctx, kind, req.DoubanID)
			if err != nil {
				http.Error(w, "豆瓣拉取详情失败："+err.Error(), http.StatusBadGateway)
				return
			}
		} else if strings.HasPrefix(strings.ToLower(strings.TrimSpace(req.ImdbID)), "tt") {
			if cfg.TmdbAPIKey != "" {
				if c := sc.FindTMDBByIMDbID(ctx, kind, req.ImdbID); c != nil && c.ExternalID > 0 {
					details, err = sc.FetchRichTMDBDetails(ctx, kind, c.ExternalID)
					if err == nil && kind != "movie" {
						for _, sg := range card.Seasons {
							if eps, sErr := sc.FetchTMDBSeasonEpisodes(ctx, c.ExternalID, sg.SeasonNum); sErr == nil {
								richEps = append(richEps, eps...)
							}
						}
					}
				}
			}
			if details == nil {
				if cands := sc.SearchCandidates(ctx, kind, req.ImdbID, nil); len(cands) > 0 {
					c := cands[0]
					details = &scraper.RichSeriesDetails{
						Kind: kind, Title: c.Title, OriginalTitle: c.OriginalTitle, Year: c.Year,
						Overview: c.Overview, Rating: c.Rating, ImdbID: req.ImdbID,
						PosterURL: c.PosterURL, BackdropURL: c.BackdropURL, Source: c.Source,
					}
				}
			}
			if details == nil {
				http.Error(w, "IMDb 绑定失败，请检查 ID 或改选豆瓣/TMDB 候选", http.StatusBadGateway)
				return
			}
		} else {
			http.Error(w, "请提供有效的 TMDB ID、豆瓣 ID、IMDb ID 或 Bangumi ID", http.StatusBadRequest)
			return
		}

		var ol *renamer.OpenListClient
		savedCfg, _ := s.Store.GetCinemaSettings(ctx)
		if savedCfg.DefaultWriteback {
			if olURL, olTok := s.resolveOpenListSession(req.SiteID, "", ""); olURL != "" {
				ol = renamer.NewOpenListClient(olURL, olTok)
				ol.HTTP = photosDirectHTTP
			}
		}
		// Persist DB metadata immediately; for multi-season shows (>6 files) run cloud NFO/poster writeback
		// asynchronously so the modal responds in <1s instead of blocking HTTP for 2 minutes!
		asyncWriteback := ol != nil && len(card.AllRemotePaths) > 6
		var syncOL *renamer.OpenListClient
		if !asyncWriteback {
			syncOL = ol
		}
		newKey, wbCount, wbDirs := s.persistRichSeries(ctx, req.SiteID, card, details, richEps, true, true, syncOL)
		if asyncWriteback {
			siteCopy := req.SiteID
			cardCopy := *card
			detailsCopy := *details
			epsCopy := append([]scraper.RichEpisodeDetails(nil), richEps...)
			go func() {
				bgCtx, cancel := context.WithTimeout(context.Background(), 6*time.Minute)
				defer cancel()
				_, _ = s.writebackSeriesAssetsToCloud(bgCtx, siteCopy, &cardCopy, &detailsCopy, epsCopy, true, ol)
			}()
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":              true,
			"new_series_key":  newKey,
			"title":           details.Title,
			"episodes_meta":   len(richEps),
			"writeback_files": wbCount,
			"writeback_async": asyncWriteback,
			"affected_dirs":   wbDirs,
		})
	})

	// 11. Toggle Watched Status (single episode or full series)
	s.mux.HandleFunc("/v1/cinema/watched", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		var req struct {
			SiteID      string   `json:"site_id"`
			RemotePath  string   `json:"remote_path,omitempty"`
			RemotePaths []string `json:"remote_paths,omitempty"`
			Watched     bool     `json:"watched"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 256*1024)).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		if strings.TrimSpace(req.SiteID) == "" {
			req.SiteID = "local-openlist"
		}
		paths := append([]string{}, req.RemotePaths...)
		if strings.TrimSpace(req.RemotePath) != "" {
			paths = append(paths, req.RemotePath)
		}
		for _, p := range paths {
			_ = s.Store.SetWatched(r.Context(), req.SiteID, p, req.Watched)
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "updated": len(paths), "watched": req.Watched})
	})

	// 12. Unified Scraper Settings GET/POST
	s.mux.HandleFunc("/v1/cinema/scraper-config", func(w http.ResponseWriter, r *http.Request) {
		switch r.Method {
		case http.MethodGet:
			cfg, err := s.Store.GetCinemaSettings(r.Context())
			if err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			_ = json.NewEncoder(w).Encode(cfg)
		case http.MethodPost:
			var cfg db.CinemaSettingsRow
			if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64*1024)).Decode(&cfg); err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			if err := s.Store.SaveCinemaSettings(r.Context(), cfg); err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			saved, _ := s.Store.GetCinemaSettings(r.Context())
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "config": saved})
		default:
			w.WriteHeader(http.StatusMethodNotAllowed)
		}
	})

	// 13. Instant TMDB Connection Tester (supports v3 API Key & v4 Read Access Token!)
	s.mux.HandleFunc("/v1/cinema/test-tmdb", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			TmdbAPIKey  string `json:"tmdb_api_key"`
			TmdbAPIBase string `json:"tmdb_api_base"`
		}
		if r.Method == http.MethodPost {
			_ = json.NewDecoder(http.MaxBytesReader(w, r.Body, 32*1024)).Decode(&req)
		}
		cfg := s.effectiveScraperConfig(r.Context(), req.TmdbAPIKey, req.TmdbAPIBase, "", "")
		ok, status, msg := scraper.New(cfg).TestTMDB(r.Context())
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":      ok,
			"status":  status,
			"message": msg,
		})
	})
}

func (s *Server) persistRichSeries(
	ctx context.Context,
	siteID string,
	card *CinemaCard,
	details *scraper.RichSeriesDetails,
	richEps []scraper.RichEpisodeDetails,
	manualLocked bool,
	forceWriteback bool,
	ol *renamer.OpenListClient,
) (string, int, []string) {
	newKey := card.SeriesKey
	if details.TmdbID != nil && *details.TmdbID > 0 {
		bucket := "tv"
		if card.Kind == "movie" {
			bucket = "movie"
		}
		newKey = fmt.Sprintf("tmdb:%s:%d", bucket, *details.TmdbID)
	} else if details.BangumiID != nil && *details.BangumiID > 0 {
		newKey = fmt.Sprintf("bgm:%d", *details.BangumiID)
	} else if details.DoubanID != nil && *details.DoubanID > 0 {
		newKey = fmt.Sprintf("douban:%d", *details.DoubanID)
	}

	castJSON := "[]"
	if len(details.Cast) > 0 {
		if raw, err := json.Marshal(details.Cast); err == nil {
			castJSON = string(raw)
		}
	}

	seriesMeta := db.CinemaSeriesMeta{
		SiteID:        siteID,
		SeriesKey:     newKey,
		Kind:          card.Kind,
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
		SeasonsCount:  details.SeasonsCount,
		Source:        details.Source,
		ManualLocked:  manualLocked,
	}
	_ = s.Store.UpsertSeriesMeta(ctx, seriesMeta)

	for _, ep := range richEps {
		_ = s.Store.UpsertEpisodeMeta(ctx, db.CinemaEpisodeMeta{
			SeriesKey:  newKey,
			SeasonNum:  ep.SeasonNum,
			EpisodeNum: ep.EpisodeNum,
			Title:      ep.Title,
			Overview:   ep.Overview,
			StillURL:   ep.StillURL,
			AirDate:    ep.AirDate,
			RuntimeMin: ep.RuntimeMin,
			Rating:     ep.Rating,
		})
	}

	// Propagate unified TMDB/Bangumi ID to every episode/version file so they ALWAYS stay merged as 1 series!
	propagateFile := func(ep CinemaEpisodeItem) {
		var sPtr, ePtr *int
		if ep.SeasonNum > 0 {
			v := ep.SeasonNum
			sPtr = &v
		}
		if ep.EpisodeNum > 0 {
			v := ep.EpisodeNum
			ePtr = &v
		}
		enr := db.MediaEnrichment{
			SiteID:        siteID,
			RemotePath:    ep.RemotePath,
			Kind:          card.Kind,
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
			Source:        details.Source,
			ManualLocked:  manualLocked,
		}
		_ = s.localLibrary().UpsertEnrichment(ctx, enr)
	}
	for _, sg := range card.Seasons {
		for _, ep := range sg.Episodes {
			propagateFile(ep)
		}
	}
	for _, v := range card.Versions {
		propagateFile(v)
	}

	// Full cloud writeback: tvshow.nfo + poster.jpg + fanart.jpg + per-episode/movie `<stem>.nfo` & `<stem>-poster.jpg`!
	// Ensures File Management across all 4 platforms displays TMDB posters immediately with ZERO FFmpeg probes,
	// and other devices hydrate from cloud NFO with ZERO duplicate TMDB scraping!
	written, affectedDirs := s.writebackSeriesAssetsToCloud(ctx, siteID, card, details, richEps, forceWriteback, ol)
	return newKey, written, affectedDirs
}
