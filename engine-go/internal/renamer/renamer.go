// Ported & adapted from LandonLi/openlist_scraper (MIT License)
// Upstream files:
// - resources/default_rules.json
// - electron/matchers/RegexEngine.ts
// - electron/services/ScannerService.ts (parseSeasonToken, buildDirectoryResolveHints, executeBatch)
// - electron/sources/OpenListSource.ts (batchRename /api/fs/batch_rename + /api/fs/rename + /api/fs/put)
// See THIRD_PARTY_LICENSES/openlist_scraper/LICENSE.
//
// Single authoritative Movie/TV/Anime Auto-Standardize Renamer in `engine-go` shared by
// Windows, macOS, iOS, and Android. Self-shot (`video_personal`) folders are NEVER renamed.

package renamer

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"path"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/scraper"
)

type OpenListEntry struct {
	Name     string `json:"name"`
	Size     int64  `json:"size"`
	IsDir    bool   `json:"is_dir"`
	Modified string `json:"modified,omitempty"`
	Sign     string `json:"sign,omitempty"`
	Thumb    string `json:"thumb,omitempty"`
	Type     int    `json:"type,omitempty"`
}

type ParsedMedia struct {
	Skip           bool   `json:"skip"`
	MediaType      string `json:"media_type"` // movie | tv | anime
	SeriesName     string `json:"series_name"`
	Season         int    `json:"season"`
	Episode        int    `json:"episode"`
	Year           string `json:"year,omitempty"`
	QualityTag     string `json:"quality_tag,omitempty"`
	RuleID         string `json:"rule_id"`
}

type RenamePlanItem struct {
	DirPath        string `json:"dir_path"`
	OldPath        string `json:"old_path"`
	NewPath        string `json:"new_path"`
	SrcName        string `json:"src_name"`
	NewName        string `json:"new_name"`
	IsSidecar      bool   `json:"is_sidecar"`
	MediaType      string `json:"media_type"`
	CanonicalTitle string `json:"canonical_title"`
	Year           string `json:"year,omitempty"`
	Season         int    `json:"season,omitempty"`
	Episode        int    `json:"episode,omitempty"`
}

type ApplyResult struct {
	Renamed int      `json:"renamed"`
	Failed  int      `json:"failed"`
	Errors  []string `json:"errors,omitempty"`
}

var (
	videoExtSet = map[string]bool{
		".mp4": true, ".mkv": true, ".mov": true, ".avi": true,
		".m4v": true, ".webm": true, ".ts": true, ".m2ts": true, ".flv": true, ".wmv": true,
	}
	sidecarSuffixes = []string{
		"-poster.jpg", "-poster.jpeg", "-poster.png", "-poster.webp",
		"-thumb.jpg", "-thumb.jpeg", "-thumb.png", "-thumb.webp",
		"-fanart.jpg", "-fanart.jpeg", "-fanart.png",
		".nfo", ".srt", ".ass", ".ssa", ".sub", ".vtt", ".sup", ".idx",
		".zh.srt", ".chs.srt", ".cht.srt", ".sc.ass", ".tc.ass", ".en.srt",
	}

	// Ported from openlist_scraper/ScannerService.ts parseSeasonToken + Chinese season folders (e.g. 第三季, 好想做一次S01)
	seasonFolderRx1    = regexp.MustCompile(`(?i)^s(?:eason)?[\s._-]*0*(\d{1,2})$`)
	seasonFolderRx2    = regexp.MustCompile(`^第?\s*0*(\d{1,2})\s*季$`)
	seasonFolderCnRx   = regexp.MustCompile(`^第\s*([一二三四五六七八九十两]{1,3})\s*季$`)
	gluedSeasonDirRx   = regexp.MustCompile(`(?i)^(.+?)(?:[\s._-]*)(?:S(?:eason)?[\s._-]*0*(\d{1,2})|第\s*0*(\d{1,2}|[一二三四五六七八九十两]{1,3})\s*季)$`)
	specialFolderRx    = regexp.MustCompile(`(?i)^(specials?|sp|ova|oad|特别篇|特典)$`)

	// Ported from openlist_scraper/resources/default_rules.json + Chinese CJK-glued (好想做一次S01E02.mp4) & Fansub patterns
	stdTVSERx         = regexp.MustCompile(`(?i)(?:^|[^A-Za-z0-9])S(\d{1,2})[.\s_-]?E(\d{1,4})(?:$|[^A-Za-z0-9])`)
	stdTVXRx          = regexp.MustCompile(`(?i)^(?P<title>.+?)[.\s_-]+(?P<season>\d{1,2})x(?P<episode>\d{1,3})\b`)
	cnEpisodeRx       = regexp.MustCompile(`(?i)^(?P<title>.*?)第\s*0*(?P<episode>\d{1,4})\s*[集话話]`)
	epOnlyRx          = regexp.MustCompile(`(?i)^(?P<title>.*?)(?:^|[.\s_\-\[\(])(?:EP?|第)\s*0*(?P<episode>\d{1,4})(?:[集话話]|$|[.\s_\]\)])`)
	animeFansubRx     = regexp.MustCompile(`^\[[^\]]+\][\s._-]*(?P<title>.+?)[\s._-]+(?:-\s*)?\[?(?P<episode>\d{2,4})\]?(?:\s|\[|\.|$)`)
	simpleDashEpRx    = regexp.MustCompile(`^(?P<title>.+?)[\s._]+-[\s._]+(?P<episode>\d{1,4})(?:\s|\[|\(|$)`)
	bareNumberEpRx    = regexp.MustCompile(`^(?:E|EP)?0*(\d{1,4})$`)
	stdMovieParenRx   = regexp.MustCompile(`^(?P<title>.+?)[.\s_]+\((?P<year>(?:19|20)\d{2})\)`)
	stdMovieYearRx    = regexp.MustCompile(`^(?P<title>.+?)[.\s_]+(?P<year>(?:19|20)\d{2})(?:[.\s_\[\(]|$)`)
	qualityTagRx      = regexp.MustCompile(`(?i)\b(2160p|4K|1080p|720p|REMUX|BluRay|WEB-DL|HDR10\+?|DV|DoVi)\b`)
	releaseNoiseRx    = regexp.MustCompile(`(?i)(\[[^\]]*\]|【[^】]*】|\([^)]*\)|\b(2160p|4k|1080p|720p|480p|remux|bluray|blu-ray|bdrip|web-dl|webrip|hdrip|hdtv|hevc|x265|x264|h\.?265|h\.?264|av1|10bit|8bit|hdr10\+?|hdr|dv|dovi|atmos|ddp5\.?1|dts-?hd|truehd|aac|flac|chs|cht|gb|big5|mp4|mkv)\b)`)
	bracketGroupRx    = regexp.MustCompile(`(?:\[([^\]]+)\]|【([^】]+)】)`)
	bracketTagNoiseRx = regexp.MustCompile(`(?i)^(全\d|第?\d+[-~]\d+季|中字|中英|双语|国语|英语|日语|韩语|蓝光|高码|内封|特效|字幕|1080p|2160p|4k|720p|\d+(\.\d+)?[gm]b?$|hdr|sdr|dv|remux|web-dl|nf版)`)
	illegalFileCharRx = regexp.MustCompile(`[\\/:*?"<>|]+`)
)

func parseChineseNumber(s string) int {
	switch strings.TrimSpace(s) {
	case "一": return 1
	case "二", "两": return 2
	case "三": return 3
	case "四": return 4
	case "五": return 5
	case "六": return 6
	case "七": return 7
	case "八": return 8
	case "九": return 9
	case "十": return 10
	case "十一": return 11
	case "十二": return 12
	case "十三": return 13
	case "十四": return 14
	case "十五": return 15
	case "十六": return 16
	case "十七": return 17
	case "十八": return 18
	case "十九": return 19
	case "二十": return 20
	}
	v, _ := strconv.Atoi(s)
	return v
}

func IsVideoFile(name string) bool {
	return videoExtSet[strings.ToLower(path.Ext(name))]
}

func ParseSeasonToken(name string) (int, bool) {
	n := strings.TrimSpace(name)
	if n == "" {
		return 0, false
	}
	if m := seasonFolderRx1.FindStringSubmatch(n); len(m) == 2 {
		v, _ := strconv.Atoi(m[1])
		return v, true
	}
	if m := seasonFolderRx2.FindStringSubmatch(n); len(m) == 2 {
		v, _ := strconv.Atoi(m[1])
		return v, true
	}
	if m := seasonFolderCnRx.FindStringSubmatch(n); len(m) == 2 {
		if v := parseChineseNumber(m[1]); v > 0 {
			return v, true
		}
	}
	if specialFolderRx.MatchString(n) {
		return 0, true
	}
	return 0, false
}

// ExtractDirHints adapts openlist_scraper ScannerService.buildDirectoryResolveHints,
// plus handles Chinese folders like `第三季` and glued `<SeriesName>S01` (e.g. `好想做一次S01`).
func ExtractDirHints(dirPath string) (seriesHint string, seasonHint int, hasSeasonHint bool) {
	cleanDir := path.Clean("/" + strings.TrimSpace(dirPath))
	if cleanDir == "/" {
		return "", 0, false
	}
	cur := strings.TrimSpace(path.Base(cleanDir))
	parentPath := path.Dir(cleanDir)
	parent := ""
	if parentPath != "/" && parentPath != "." {
		parent = strings.TrimSpace(path.Base(parentPath))
	}
	if s, ok := ParseSeasonToken(cur); ok {
		hasSeasonHint = true
		seasonHint = s
		if parent != "" {
			if _, parentIsSeason := ParseSeasonToken(parent); !parentIsSeason {
				seriesHint = CleanTitleFragment(parent)
			}
		}
		return seriesHint, seasonHint, hasSeasonHint
	}
	// Handle glued `<SeriesName>S01` / `<SeriesName> 第一季` folder names like `好想做一次S01`
	if m := gluedSeasonDirRx.FindStringSubmatch(cur); len(m) == 4 {
		candTitle := CleanTitleFragment(m[1])
		sNum := 0
		if m[2] != "" {
			sNum, _ = strconv.Atoi(m[2])
		} else if m[3] != "" {
			sNum = parseChineseNumber(m[3])
		}
		if sNum > 0 {
			if candTitle == "" && parent != "" {
				candTitle = CleanTitleFragment(parent)
			}
			return candTitle, sNum, true
		}
	}
	seriesHint = CleanTitleFragment(cur)
	if parent != "" {
		if s, ok := ParseSeasonToken(parent); ok {
			hasSeasonHint = true
			seasonHint = s
		}
	}
	return seriesHint, seasonHint, hasSeasonHint
}

func CleanTitleFragment(raw string) string {
	s := strings.TrimSpace(raw)
	// Keep year out of title cleanup if appended in parentheses
	s = stdMovieParenRx.ReplaceAllString(s, "$1")
	s = releaseNoiseRx.ReplaceAllString(s, " ")
	s = strings.NewReplacer(".", " ", "_", " ").Replace(s)
	s = strings.Join(strings.Fields(s), " ")
	s = strings.Trim(s, " -—·_.")
	if s == "" {
		// Handle Chinese release folders where the show name itself is inside leading brackets:
		// e.g. `[好想做一次][全1-4季][英语中字][1080P蓝光][47G]` -> `好想做一次`
		for _, m := range bracketGroupRx.FindAllStringSubmatch(raw, -1) {
			cand := strings.TrimSpace(m[1])
			if cand == "" {
				cand = strings.TrimSpace(m[2])
			}
			if cand == "" || bracketTagNoiseRx.MatchString(cand) {
				continue
			}
			return strings.Trim(cand, " -—·_.")
		}
	}
	return s
}

func SanitizeFilename(name string) string {
	clean := illegalFileCharRx.ReplaceAllString(strings.TrimSpace(name), " ")
	clean = strings.Join(strings.Fields(clean), " ")
	return strings.Trim(clean, ". ")
}

func extractYear(raw string) string {
	if m := stdMovieParenRx.FindStringSubmatch(raw); len(m) >= 3 {
		return m[2]
	}
	if m := stdMovieYearRx.FindStringSubmatch(raw); len(m) >= 3 {
		return m[2]
	}
	return ""
}

func extractQuality(raw string) string {
	m := qualityTagRx.FindString(raw)
	if m == "" {
		return ""
	}
	u := strings.ToUpper(m)
	if u == "2160P" {
		return "4K"
	}
	return m
}

func ParseMediaItem(dirPath, fileName, scopeKind string) ParsedMedia {
	if scopeKind == "video_personal" || !IsVideoFile(fileName) {
		return ParsedMedia{Skip: true}
	}
	ext := path.Ext(fileName)
	stem := strings.TrimSuffix(fileName, ext)
	seriesHint, seasonHint, hasSeasonHint := ExtractDirHints(dirPath)
	quality := extractQuality(stem)
	year := extractYear(stem)
	if year == "" {
		year = extractYear(path.Base(dirPath))
	}

	// Explicit movie mode or movie pattern without episode marker
	if scopeKind == "movie" {
		title := CleanTitleFragment(stem)
		if m := stdMovieParenRx.FindStringSubmatch(stem); len(m) >= 3 {
			title = CleanTitleFragment(m[1])
			year = m[2]
		} else if m := stdMovieYearRx.FindStringSubmatch(stem); len(m) >= 3 {
			title = CleanTitleFragment(m[1])
			year = m[2]
		}
		if title == "" {
			title = seriesHint
		}
		if title == "" {
			title = stem
		}
		return ParsedMedia{
			MediaType:  "movie",
			SeriesName: title,
			Year:       year,
			QualityTag: quality,
			RuleID:     "standard_movie",
		}
	}

	// TV / Anime patterns (adapted from openlist_scraper default_rules.json + Chinese fansub rules)
	kind := scopeKind
	if kind != "anime" {
		kind = "tv"
	}
	defaultSeason := 1
	if hasSeasonHint {
		defaultSeason = seasonHint
	}

	if idx := stdTVSERx.FindStringSubmatchIndex(stem); len(idx) >= 6 {
		s, _ := strconv.Atoi(stem[idx[2]:idx[3]])
		ep, _ := strconv.Atoi(stem[idx[4]:idx[5]])
		// idx[2] starts at the digits after 'S', so 'S' is at idx[2]-1
		sPos := idx[2] - 1
		if sPos < 0 {
			sPos = 0
		}
		title := CleanTitleFragment(stem[:sPos])
		if title == "" {
			title = seriesHint
		}
		return ParsedMedia{MediaType: kind, SeriesName: title, Season: s, Episode: ep, Year: year, QualityTag: quality, RuleID: "standard_tv_s_e"}
	}
	if m := stdTVXRx.FindStringSubmatch(stem); len(m) >= 4 {
		s, _ := strconv.Atoi(m[2])
		ep, _ := strconv.Atoi(m[3])
		title := CleanTitleFragment(m[1])
		if title == "" {
			title = seriesHint
		}
		return ParsedMedia{MediaType: kind, SeriesName: title, Season: s, Episode: ep, Year: year, QualityTag: quality, RuleID: "standard_tv_x"}
	}
	if m := cnEpisodeRx.FindStringSubmatch(stem); len(m) >= 3 {
		ep, _ := strconv.Atoi(m[2])
		title := CleanTitleFragment(m[1])
		if title == "" {
			title = seriesHint
		}
		return ParsedMedia{MediaType: kind, SeriesName: title, Season: defaultSeason, Episode: ep, Year: year, QualityTag: quality, RuleID: "cn_episode"}
	}
	if m := animeFansubRx.FindStringSubmatch(stem); len(m) >= 3 {
		ep, _ := strconv.Atoi(m[2])
		title := CleanTitleFragment(m[1])
		if title == "" {
			title = seriesHint
		}
		return ParsedMedia{MediaType: kind, SeriesName: title, Season: defaultSeason, Episode: ep, Year: year, QualityTag: quality, RuleID: "anime_fansub_brackets"}
	}
	if m := simpleDashEpRx.FindStringSubmatch(stem); len(m) >= 3 {
		ep, _ := strconv.Atoi(m[2])
		title := CleanTitleFragment(m[1])
		if title == "" {
			title = seriesHint
		}
		return ParsedMedia{MediaType: kind, SeriesName: title, Season: defaultSeason, Episode: ep, Year: year, QualityTag: quality, RuleID: "simple_dash_episode"}
	}
	if m := epOnlyRx.FindStringSubmatch(stem); len(m) >= 3 {
		ep, _ := strconv.Atoi(m[2])
		title := CleanTitleFragment(m[1])
		if title == "" {
			title = seriesHint
		}
		return ParsedMedia{MediaType: kind, SeriesName: title, Season: defaultSeason, Episode: ep, Year: year, QualityTag: quality, RuleID: "ep_prefix"}
	}
	if m := bareNumberEpRx.FindStringSubmatch(strings.TrimSpace(stem)); len(m) == 2 && seriesHint != "" {
		ep, _ := strconv.Atoi(m[1])
		return ParsedMedia{MediaType: kind, SeriesName: seriesHint, Season: defaultSeason, Episode: ep, Year: year, QualityTag: quality, RuleID: "bare_number_dir_hint"}
	}

	// Fallback: if dirPath is a movie-like folder and no episode number detected
	title := CleanTitleFragment(stem)
	if title == "" {
		title = seriesHint
	}
	return ParsedMedia{MediaType: "movie", SeriesName: title, Year: year, QualityTag: quality, RuleID: "fallback_movie"}
}

// FormatStandardName generates Emby / Jellyfin / Infuse / Kodi standard filenames (adapted from openlist_scraper ScannerService.executeBatch).
func FormatStandardName(parsed ParsedMedia, canonicalTitle, canonicalYear, ext string, maxEpisodeInDir int) string {
	title := SanitizeFilename(canonicalTitle)
	if title == "" {
		title = SanitizeFilename(parsed.SeriesName)
	}
	yr := strings.TrimSpace(canonicalYear)
	if yr == "" {
		yr = parsed.Year
	}
	if parsed.MediaType == "movie" || parsed.Episode <= 0 {
		if yr != "" {
			return fmt.Sprintf("%s (%s)%s", title, yr, ext)
		}
		return title + ext
	}
	epDigits := 2
	if maxEpisodeInDir >= 100 {
		epDigits = len(strconv.Itoa(maxEpisodeInDir))
	}
	epFmt := fmt.Sprintf("%%0%dd", epDigits)
	return fmt.Sprintf("%s - S%02dE"+epFmt+"%s", title, parsed.Season, parsed.Episode, ext)
}

type OpenListClient struct {
	BaseURL string
	Token   string
	HTTP    *http.Client
}

func NewOpenListClient(baseURL, token string) *OpenListClient {
	return &OpenListClient{
		BaseURL: strings.TrimRight(strings.TrimSpace(baseURL), "/"),
		Token:   strings.TrimSpace(token),
		HTTP:    &http.Client{Timeout: 20 * time.Second},
	}
}

func (c *OpenListClient) ListDir(ctx context.Context, dirPath string) ([]OpenListEntry, error) {
	reqPath := path.Clean("/" + strings.TrimSpace(dirPath))
	payload, _ := json.Marshal(map[string]any{
		"path":     reqPath,
		"password": "",
		"page":     1,
		"per_page": 0,
		"refresh":  false,
	})
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.BaseURL+"/api/fs/list", bytes.NewReader(payload))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	if c.Token != "" {
		req.Header.Set("Authorization", c.Token)
	}
	resp, err := c.HTTP.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
	var parsed struct {
		Code    int    `json:"code"`
		Message string `json:"message"`
		Data    struct {
			Content []OpenListEntry `json:"content"`
		} `json:"data"`
	}
	if err := json.Unmarshal(body, &parsed); err != nil {
		return nil, err
	}
	if parsed.Code != 200 {
		return nil, fmt.Errorf("openlist list failed (%d): %s", parsed.Code, parsed.Message)
	}
	return parsed.Data.Content, nil
}

// BatchRename executes OpenList `/api/fs/batch_rename` in chunks of 20 (ported from openlist_scraper OpenListSource.ts),
// falling back to single `/api/fs/rename` if a driver rejects batch_rename.
func (c *OpenListClient) BatchRename(ctx context.Context, srcDir string, pairs [][2]string) (int, []string) {
	if len(pairs) == 0 {
		return 0, nil
	}
	cleanDir := path.Clean("/" + strings.TrimSpace(srcDir))
	const batchSize = 20
	renamed := 0
	var errs []string

	for i := 0; i < len(pairs); i += batchSize {
		end := i + batchSize
		if end > len(pairs) {
			end = len(pairs)
		}
		chunk := pairs[i:end]
		objs := make([]map[string]string, 0, len(chunk))
		for _, p := range chunk {
			objs = append(objs, map[string]string{"src_name": p[0], "new_name": p[1]})
		}
		if err := c.postBatchRename(ctx, cleanDir, objs); err == nil {
			renamed += len(chunk)
		} else {
			// Fallback to individual /api/fs/rename per file
			for _, p := range chunk {
				oldPath := path.Join(cleanDir, p[0])
				if rErr := c.RenameOne(ctx, oldPath, p[1]); rErr == nil {
					renamed++
				} else {
					errs = append(errs, fmt.Sprintf("%s -> %s: %v", p[0], p[1], rErr))
				}
			}
		}
		if end < len(pairs) {
			time.Sleep(80 * time.Millisecond)
		}
	}
	return renamed, errs
}

func (c *OpenListClient) postBatchRename(ctx context.Context, srcDir string, objs []map[string]string) error {
	payload, _ := json.Marshal(map[string]any{
		"src_dir":        srcDir,
		"rename_objects": objs,
	})
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.BaseURL+"/api/fs/batch_rename", bytes.NewReader(payload))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	if c.Token != "" {
		req.Header.Set("Authorization", c.Token)
	}
	resp, err := c.HTTP.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	var res struct {
		Code    int    `json:"code"`
		Message string `json:"message"`
	}
	if err := json.Unmarshal(body, &res); err != nil {
		return err
	}
	if res.Code != 200 {
		return fmt.Errorf("batch_rename %d: %s", res.Code, res.Message)
	}
	return nil
}

func (c *OpenListClient) RenameOne(ctx context.Context, oldPath, newName string) error {
	payload, _ := json.Marshal(map[string]string{
		"path": oldPath,
		"name": newName,
	})
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.BaseURL+"/api/fs/rename", bytes.NewReader(payload))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	if c.Token != "" {
		req.Header.Set("Authorization", c.Token)
	}
	resp, err := c.HTTP.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	var res struct {
		Code    int    `json:"code"`
		Message string `json:"message"`
	}
	if err := json.Unmarshal(body, &res); err != nil {
		return err
	}
	if res.Code != 200 {
		return fmt.Errorf("rename %d: %s", res.Code, res.Message)
	}
	return nil
}

func (c *OpenListClient) WriteFile(ctx context.Context, remotePath string, content []byte) error {
	enc := url.QueryEscape(remotePath)
	req, err := http.NewRequestWithContext(ctx, http.MethodPut, c.BaseURL+"/api/fs/put?path="+enc, bytes.NewReader(content))
	if err != nil {
		return err
	}
	if c.Token != "" {
		req.Header.Set("Authorization", c.Token)
	}
	req.Header.Set("File-Path", enc)
	req.Header.Set("Content-Type", "application/octet-stream")
	resp, err := c.HTTP.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	var res struct {
		Code    int    `json:"code"`
		Message string `json:"message"`
	}
	if err := json.Unmarshal(body, &res); err != nil {
		return err
	}
	if res.Code != 200 {
		return fmt.Errorf("put %d: %s", res.Code, res.Message)
	}
	return nil
}

type canonicalCacheEntry struct {
	Title string
	Year  string
}

// PlanDirectoryRenames walks up to 40 subdirectories under rootDir, parses every movie/TV/anime file,
// optionally resolves canonical titles via TMDB/Bangumi (once per series), and pairs sibling subtitles/NFO/posters.
func PlanDirectoryRenames(
	ctx context.Context,
	client *OpenListClient,
	sc *scraper.Scraper,
	rootDir string,
	scopeKind string,
	resolveOnline bool,
) ([]RenamePlanItem, error) {
	if scopeKind == "video_personal" {
		return nil, nil
	}
	cleanRoot := path.Clean("/" + strings.TrimSpace(rootDir))
	type dirTask struct {
		path  string
		depth int
	}
	queue := []dirTask{{path: cleanRoot, depth: 0}}
	visited := 0
	canonicalCache := map[string]canonicalCacheEntry{}
	onlineTimeouts := 0
	var plan []RenamePlanItem

	for len(queue) > 0 && visited < 40 {
		cur := queue[0]
		queue = queue[1:]
		visited++

		entries, err := client.ListDir(ctx, cur.path)
		if err != nil {
			if visited == 1 {
				return nil, err
			}
			continue
		}

		var videos []OpenListEntry
		fileSet := map[string]bool{}
		for _, e := range entries {
			if e.IsDir {
				if cur.depth < 3 {
					queue = append(queue, dirTask{path: path.Join(cur.path, e.Name), depth: cur.depth + 1})
				}
			} else {
				fileSet[e.Name] = true
				if IsVideoFile(e.Name) {
					videos = append(videos, e)
				}
			}
		}
		if len(videos) == 0 {
			continue
		}

		sort.Slice(videos, func(i, j int) bool { return videos[i].Name < videos[j].Name })
		parsedList := make([]ParsedMedia, len(videos))
		maxEp := 0
		for i, v := range videos {
			p := ParseMediaItem(cur.path, v.Name, scopeKind)
			parsedList[i] = p
			if p.Episode > maxEp {
				maxEp = p.Episode
			}
		}

		usedTargets := map[string]bool{}
		for name := range fileSet {
			usedTargets[strings.ToLower(name)] = true
		}

		for i, v := range videos {
			p := parsedList[i]
			if p.Skip || p.SeriesName == "" {
				continue
			}

			canonTitle := p.SeriesName
			canonYear := p.Year
			if resolveOnline && sc != nil && onlineTimeouts < 2 {
				cacheKey := strings.ToLower(p.MediaType + "|" + p.SeriesName + "|" + p.Year)
				if cached, ok := canonicalCache[cacheKey]; ok {
					canonTitle, canonYear = cached.Title, cached.Year
				} else {
					var yrPtr *int
					if y, err := strconv.Atoi(p.Year); err == nil && y > 1900 {
						yrPtr = &y
					}
					// Strictly bound each online canonical lookup to 6s so slow/blocked TMDB NEVER stalls rename preview!
					lookupCtx, cancelLookup := context.WithTimeout(ctx, 6*time.Second)
					startLookup := time.Now()
					cands := sc.SearchCandidates(lookupCtx, p.MediaType, p.SeriesName, yrPtr)
					cancelLookup()
					if len(cands) > 0 && strings.TrimSpace(cands[0].Title) != "" {
						canonTitle = cands[0].Title
						if cands[0].Year != nil && *cands[0].Year > 0 {
							canonYear = strconv.Itoa(*cands[0].Year)
						}
						onlineTimeouts = 0
					} else if time.Since(startLookup) >= 5*time.Second {
						onlineTimeouts++
					}
					canonicalCache[cacheKey] = canonicalCacheEntry{Title: canonTitle, Year: canonYear}
				}
			}

			ext := path.Ext(v.Name)
			targetName := FormatStandardName(p, canonTitle, canonYear, ext, maxEp)
			if targetName == "" || targetName == v.Name {
				continue
			}
			// Avoid collision if another file already has that exact name (e.g. 4K + 1080p dual versions)
			if usedTargets[strings.ToLower(targetName)] {
				base := strings.TrimSuffix(targetName, ext)
				tag := p.QualityTag
				if tag == "" {
					tag = fmt.Sprintf("v%d", i+1)
				}
				candidate := fmt.Sprintf("%s [%s]%s", base, tag, ext)
				if usedTargets[strings.ToLower(candidate)] || candidate == v.Name {
					continue
				}
				targetName = candidate
			}
			usedTargets[strings.ToLower(targetName)] = true

			plan = append(plan, RenamePlanItem{
				DirPath:        cur.path,
				OldPath:        path.Join(cur.path, v.Name),
				NewPath:        path.Join(cur.path, targetName),
				SrcName:        v.Name,
				NewName:        targetName,
				IsSidecar:      false,
				MediaType:      p.MediaType,
				CanonicalTitle: canonTitle,
				Year:           canonYear,
				Season:         p.Season,
				Episode:        p.Episode,
			})

			// Automatically pair sibling sidecars (.nfo, subtitles, posters) sharing the old video stem!
			oldStem := strings.TrimSuffix(v.Name, ext)
			newStem := strings.TrimSuffix(targetName, path.Ext(targetName))
			for _, e := range entries {
				if e.IsDir || e.Name == v.Name {
					continue
				}
				lowerName := strings.ToLower(e.Name)
				lowerStem := strings.ToLower(oldStem)
				if !strings.HasPrefix(lowerName, lowerStem) {
					continue
				}
				tail := e.Name[len(oldStem):]
				lowerTail := strings.ToLower(tail)
				matchedSidecar := false
				for _, suf := range sidecarSuffixes {
					if lowerTail == suf {
						matchedSidecar = true
						break
					}
				}
				if !matchedSidecar {
					continue
				}
				newSidecar := newStem + tail
				if newSidecar == e.Name || usedTargets[strings.ToLower(newSidecar)] {
					continue
				}
				usedTargets[strings.ToLower(newSidecar)] = true
				plan = append(plan, RenamePlanItem{
					DirPath:        cur.path,
					OldPath:        path.Join(cur.path, e.Name),
					NewPath:        path.Join(cur.path, newSidecar),
					SrcName:        e.Name,
					NewName:        newSidecar,
					IsSidecar:      true,
					MediaType:      p.MediaType,
					CanonicalTitle: canonTitle,
					Year:           canonYear,
					Season:         p.Season,
					Episode:        p.Episode,
				})
			}
		}
	}
	return plan, nil
}

func ApplyPlan(ctx context.Context, client *OpenListClient, items []RenamePlanItem) ApplyResult {
	byDir := map[string][][2]string{}
	var dirOrder []string
	for _, it := range items {
		if it.SrcName == "" || it.NewName == "" || it.SrcName == it.NewName {
			continue
		}
		if _, ok := byDir[it.DirPath]; !ok {
			dirOrder = append(dirOrder, it.DirPath)
		}
		byDir[it.DirPath] = append(byDir[it.DirPath], [2]string{it.SrcName, it.NewName})
	}
	sort.Strings(dirOrder)
	var out ApplyResult
	for _, dir := range dirOrder {
		pairs := byDir[dir]
		okCount, errs := client.BatchRename(ctx, dir, pairs)
		out.Renamed += okCount
		out.Failed += len(pairs) - okCount
		out.Errors = append(out.Errors, errs...)
	}
	return out
}
