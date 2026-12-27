package scraper

import (
	"bytes"
	"context"
	"encoding/json"
	"encoding/xml"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
)

// Single authoritative Cinema Scraper for all 4 platforms.
// Strict Rules:
// 1. Personal/self-shot videos (`video_personal`) ALWAYS read existing sibling `.nfo` & local poster first
//    and NEVER contact TMDB/Bangumi unless explicitly requested via Manual Fix-Match.
// 2. Manual Fix-Match operates on ONE single remote_path only (never touches sibling files) and marks `manual_locked = true`.

type Config struct {
	TmdbAPIKey       string `json:"tmdb_api_key"`
	TmdbAPIBase      string `json:"tmdb_api_base"`
	TmdbImageBase    string `json:"tmdb_image_base"`
	BangumiBase      string `json:"bangumi_base"`
	DoubanBase       string `json:"douban_base,omitempty"`
	DoubanMobileBase string `json:"douban_mobile_base,omitempty"`
	ImdbBase         string `json:"imdb_base,omitempty"`
}

type MatchCandidate struct {
	Source        string   `json:"source"` // tmdb | douban | bangumi | imdb
	ExternalID    int      `json:"external_id"`
	ImdbID        string   `json:"imdb_id,omitempty"`
	Kind          string   `json:"kind"` // movie | tv | anime
	Title         string   `json:"title"`
	OriginalTitle string   `json:"original_title"`
	Year          *int     `json:"year,omitempty"`
	Rating        *float64 `json:"rating,omitempty"`
	Overview      string   `json:"overview"`
	PosterURL     string   `json:"poster_url"`
	BackdropURL   string   `json:"backdrop_url"`
	Score         float64  `json:"score,omitempty"`
}

type ParsedTitle struct {
	CleanTitle string
	Year       *int
	Season     *int
	Episode    *int
}

var (
	seRx          = regexp.MustCompile(`(?i)(?:^|[^A-Za-z0-9])S(\d{1,2})[ ._-]?E(\d{1,4})(?:$|[^A-Za-z0-9])`)
	cnEpRx        = regexp.MustCompile(`第\s*0*(\d{1,4})\s*[集话話]`)
	yearRx        = regexp.MustCompile(`(?:^|[^0-9])(19\d{2}|20\d{2})(?:$|[^0-9])`)
	noiseRx       = regexp.MustCompile(`(?i)(\[[^\]]*\]|【[^】]*】|\([^)]*\)|\b(2160p|4k|1080p|720p|remux|bluray|blu-ray|web-dl|hevc|x265|x264|hdr10\+?|10bit|dv|atmos)\b)`)
	bracketGrpRx  = regexp.MustCompile(`(?:\[([^\]]+)\]|【([^】]+)】)`)
	bracketMetaRx = regexp.MustCompile(`(?i)^(全\d|第?\d+[-~]\d+季|中字|中英|双语|国语|英语|日语|韩语|蓝光|高码|内封|特效|字幕|1080p|2160p|4k|720p|\d+(\.\d+)?[gm]b?$|hdr|sdr|dv|remux|web-dl|nf版)`)
)

func extractBracketTitleFallback(raw string) string {
	for _, m := range bracketGrpRx.FindAllStringSubmatch(raw, -1) {
		cand := strings.TrimSpace(m[1])
		if cand == "" {
			cand = strings.TrimSpace(m[2])
		}
		if cand == "" || bracketMetaRx.MatchString(cand) {
			continue
		}
		return cand
	}
	return ""
}

func ParseVideoTitle(fileName string) ParsedTitle {
	stem := fileName
	if dot := strings.LastIndex(stem, "."); dot > 0 {
		stem = stem[:dot]
	}
	var out ParsedTitle
	cut := len(stem)
	if m := seRx.FindStringSubmatchIndex(stem); m != nil {
		s, _ := strconv.Atoi(stem[m[2]:m[3]])
		e, _ := strconv.Atoi(stem[m[4]:m[5]])
		out.Season, out.Episode = &s, &e
		// m[2] is the start of season digits, so 'S' is right before m[2]
		sPos := m[2] - 1
		if sPos >= 0 && sPos < cut {
			cut = sPos
		}
	} else if m := cnEpRx.FindStringSubmatchIndex(stem); m != nil {
		s := 1
		e, _ := strconv.Atoi(stem[m[2]:m[3]])
		out.Season, out.Episode = &s, &e
		if m[0] < cut {
			cut = m[0]
		}
	}
	if matches := yearRx.FindAllStringSubmatchIndex(stem, -1); len(matches) > 0 {
		last := matches[len(matches)-1]
		y, _ := strconv.Atoi(stem[last[2]:last[3]])
		out.Year = &y
		if out.Season == nil && last[2] < cut {
			cut = last[2]
		}
	}
	prefix := stem[:cut]
	clean := noiseRx.ReplaceAllString(prefix, " ")
	clean = strings.NewReplacer(".", " ", "_", " ").Replace(clean)
	clean = strings.Trim(strings.Join(strings.Fields(clean), " "), " -—·")
	if clean == "" {
		clean = extractBracketTitleFallback(prefix)
	}
	if clean == "" {
		clean = stem
	}
	out.CleanTitle = clean
	return out
}

// ParseKodiNFO parses existing Kodi/Emby/Jellyfin `.nfo` XML so personal & pre-scraped videos skip online APIs.
func ParseKodiNFO(xmlStr, siteID, remotePath, defaultKind string) *db.MediaEnrichment {
	if !strings.Contains(xmlStr, "<") {
		return nil
	}
	type nfoIn struct {
		Title         string   `xml:"title"`
		OriginalTitle string   `xml:"originaltitle"`
		Year          int      `xml:"year"`
		Rating        float64  `xml:"rating"`
		Plot          string   `xml:"plot"`
		TmdbID        int      `xml:"tmdbid"`
		BangumiID     int      `xml:"bangumiid"`
		Season        int      `xml:"season"`
		Episode       int      `xml:"episode"`
		Genres        []string `xml:"genre"`
	}
	var doc nfoIn
	if err := xml.Unmarshal([]byte(xmlStr), &doc); err != nil || strings.TrimSpace(doc.Title) == "" {
		return nil
	}
	var yr, tmdb, bgm, sNum, eNum *int
	var rat *float64
	if doc.Year > 0 {
		v := doc.Year
		yr = &v
	}
	if doc.Rating > 0 {
		v := doc.Rating
		rat = &v
	}
	if doc.TmdbID > 0 {
		v := doc.TmdbID
		tmdb = &v
	}
	if doc.BangumiID > 0 {
		v := doc.BangumiID
		bgm = &v
	}
	if doc.Season > 0 {
		v := doc.Season
		sNum = &v
	}
	if doc.Episode > 0 {
		v := doc.Episode
		eNum = &v
	}
	return &db.MediaEnrichment{
		SiteID: siteID, RemotePath: remotePath, Kind: defaultKind,
		Title: strings.TrimSpace(doc.Title), OriginalTitle: strings.TrimSpace(doc.OriginalTitle),
		Year: yr, Overview: strings.TrimSpace(doc.Plot), Rating: rat,
		TmdbID: tmdb, BangumiID: bgm, SeasonNum: sNum, EpisodeNum: eNum,
		Genres: strings.Join(doc.Genres, " · "), CastJSON: "[]",
		Source: "cloud_nfo", UpdatedAt: float64(time.Now().Unix()),
	}
}

type Scraper struct {
	Client *http.Client
	Cfg    Config
}

func New(cfg Config) *Scraper {
	if cfg.TmdbAPIBase == "" {
		cfg.TmdbAPIBase = "https://api.themoviedb.org/3"
	}
	if cfg.TmdbImageBase == "" {
		cfg.TmdbImageBase = "https://image.tmdb.org/t/p/w500"
	}
	if cfg.BangumiBase == "" {
		cfg.BangumiBase = "https://api.bgm.tv"
	}
	return &Scraper{Client: &http.Client{Timeout: 12 * time.Second}, Cfg: cfg}
}

func (s *Scraper) ScrapeOne(ctx context.Context, siteID, remotePath, fileName, kind, existingNfoXML string) *db.MediaEnrichment {
	parsed := ParseVideoTitle(fileName)
	now := float64(time.Now().Unix())

	// 1. Always prefer existing sibling `.nfo` first — even for personal/self-shot videos!
	if strings.TrimSpace(existingNfoXML) != "" {
		if fromNfo := ParseKodiNFO(existingNfoXML, siteID, remotePath, kind); fromNfo != nil {
			return fromNfo
		}
	}

	// 2. Strict Policy: personal/self-shot videos NEVER call external TMDB/Bangumi APIs!
	if kind != "movie" && kind != "tv" && kind != "anime" {
		return &db.MediaEnrichment{
			SiteID: siteID, RemotePath: remotePath, Kind: "video_personal",
			Title: parsed.CleanTitle, Year: parsed.Year, SeasonNum: parsed.Season, EpisodeNum: parsed.Episode,
			CastJSON: "[]", Source: "local_index", UpdatedAt: now,
		}
	}

	// 3. Extract explicit IDs from path/filename first (e.g. `超人(2025)/tmdb-1061474/movie.mkv`), then fuzzy-scored SmartMatch!
	ids := ExtractExplicitIDs(remotePath + "/" + fileName)
	if best, _ := s.SmartMatch(ctx, kind, parsed.CleanTitle, "", parsed.Year, ids); best != nil {
		return CandidateToEnrichment(siteID, remotePath, *best, parsed.Season, parsed.Episode, false)
	}
	return &db.MediaEnrichment{
		SiteID: siteID, RemotePath: remotePath, Kind: kind,
		Title: parsed.CleanTitle, Year: parsed.Year, SeasonNum: parsed.Season, EpisodeNum: parsed.Episode,
		CastJSON: "[]", Source: "filename", UpdatedAt: now,
	}
}

// SmartMatch resolves the best authoritative candidate using MoviePilot + Filmly/网易爆米花 multi-stage logic:
//  1. Explicit IDs (`tmdb-1061474`, `tt5950044`, `douban-12345`, `bgm-12345`) beat ALL text searches (100% accuracy).
//  2. Censored/obfuscated query expansion (`x球大战` -> `球大战`, `R 瑞克和莫D` -> `瑞克和莫`) + bilingual AltTitle.
//  3. Multi-source candidate pool: TMDB (when key set) + Douban (free, no key!) + IMDb Suggest (free!) + Bangumi (free!).
//  4. Wildcard-aware fuzzy scoring + year verification + strict confidence threshold (MinAutoMatchScore = 0.55)
//     so bogus results like "Netflix Tudum 2025" or "唐宫夜宴" are NEVER accepted!
//  5. Automatic Douban/IMDb -> TMDB bridging when TMDB API key is configured.
func (s *Scraper) SmartMatch(ctx context.Context, kind, query, altQuery string, year *int, ids ExplicitIDs) (*MatchCandidate, float64) {
	// Stage 1: Explicit IDs ALWAYS win immediately (ZERO guesswork!)
	if ids.TmdbID > 0 && strings.TrimSpace(s.Cfg.TmdbAPIKey) != "" {
		if c := s.fetchTMDBByID(ctx, kind, ids.TmdbID); c != nil {
			c.Score = 1.20
			return c, 1.20
		}
		// If kind bucket mismatched (e.g. movie in tv scope), try opposite TMDB media bucket
		altKind := "movie"
		if kind == "movie" {
			altKind = "tv"
		}
		if c := s.fetchTMDBByID(ctx, altKind, ids.TmdbID); c != nil {
			c.Score = 1.15
			return c, 1.15
		}
	}
	if ids.BangumiID > 0 {
		if c := s.fetchBangumiByID(ctx, ids.BangumiID); c != nil {
			c.Score = 1.20
			return c, 1.20
		}
	}
	if ids.ImdbID != "" {
		if strings.TrimSpace(s.Cfg.TmdbAPIKey) != "" {
			if c := s.FindTMDBByIMDbID(ctx, kind, ids.ImdbID); c != nil {
				c.Score = 1.18
				return c, 1.18
			}
		}
		if d := s.FetchIMDbTitle(ctx, kind, ids.ImdbID, nil); d != nil {
			return &MatchCandidate{Source: "imdb", ImdbID: d.ImdbID, Kind: d.Kind,
				Title: d.Title, OriginalTitle: d.OriginalTitle, Year: d.Year, Rating: d.Rating,
				Overview: d.Overview, PosterURL: d.PosterURL, Score: 1.10}, 1.10
		}
		if ids.DoubanID == 0 {
			return nil, 0
		}
	}
	if ids.DoubanID > 0 {
		if d, err := s.FetchRichDoubanDetails(ctx, kind, ids.DoubanID); err == nil && d != nil {
			if strings.TrimSpace(s.Cfg.TmdbAPIKey) != "" {
				if bridged := s.bridgeDoubanToTMDB(ctx, kind, d); bridged != nil {
					bridged.Score = 1.15
					return bridged, 1.15
				}
			}
			return &MatchCandidate{
				Source: "douban", ExternalID: ids.DoubanID, ImdbID: d.ImdbID, Kind: d.Kind,
				Title: d.Title, OriginalTitle: d.OriginalTitle, Year: d.Year, Rating: d.Rating,
				Overview: d.Overview, PosterURL: d.PosterURL, BackdropURL: d.BackdropURL, Score: 1.12,
			}, 1.12
		}
	}

	// Stage 2: Multi-query + multi-source candidate gathering (including censored-name expansion!)
	cands := s.collectMultiSourceCandidates(ctx, kind, query, altQuery, year)
	if len(cands) == 0 {
		return nil, 0
	}

	best, bestScore := PickBestCandidate(query, altQuery, kind, year, cands)
	if best == nil {
		return nil, bestScore
	}

	// Stage 3: If best match came from Douban or IMDb (e.g. censored `x球大战` -> Douban `星球大战`)
	// AND TMDB key IS configured, automatically bridge to TMDB so we get ClearLogo, Backdrop & episode stills!
	if strings.TrimSpace(s.Cfg.TmdbAPIKey) != "" && best.Source != "tmdb" && kind != "anime" {
		if best.Source == "imdb" && best.ImdbID != "" {
			if bridged := s.FindTMDBByIMDbID(ctx, kind, best.ImdbID); bridged != nil {
				bridged.Score = bestScore
				return bridged, bestScore
			}
		}
		if best.Source == "douban" && best.ExternalID > 0 {
			// Quick TMDB lookup using Douban's clean unmasked Chinese/original title + year!
			tmCands := s.searchTMDB(ctx, kind, best.Title, best.Year)
			if len(tmCands) == 0 && best.OriginalTitle != "" {
				tmCands = s.searchTMDB(ctx, kind, best.OriginalTitle, best.Year)
			}
			if bridged, bScore := PickBestCandidate(best.Title, best.OriginalTitle, kind, best.Year, tmCands); bridged != nil && bScore >= 0.72 {
				bridged.Score = bScore
				return bridged, bScore
			}
			// Fallback: fetch Douban detail to grab IMDb ID and bridge via TMDB /find/
			if d, err := s.FetchRichDoubanDetails(ctx, kind, best.ExternalID); err == nil && d != nil {
				if bridged := s.bridgeDoubanToTMDB(ctx, kind, d); bridged != nil {
					bridged.Score = bestScore
					return bridged, bestScore
				}
			}
		}
	}

	return best, bestScore
}

func (s *Scraper) bridgeDoubanToTMDB(ctx context.Context, kind string, d *RichSeriesDetails) *MatchCandidate {
	if d == nil || strings.TrimSpace(s.Cfg.TmdbAPIKey) == "" {
		return nil
	}
	if d.ImdbID != "" {
		if c := s.FindTMDBByIMDbID(ctx, kind, d.ImdbID); c != nil {
			return c
		}
	}
	tmCands := s.searchTMDB(ctx, kind, d.Title, d.Year)
	if len(tmCands) == 0 && d.OriginalTitle != "" {
		tmCands = s.searchTMDB(ctx, kind, d.OriginalTitle, d.Year)
	}
	if bridged, score := PickBestCandidate(d.Title, d.OriginalTitle, kind, d.Year, tmCands); bridged != nil && score >= 0.72 {
		return bridged
	}
	return nil
}

func (s *Scraper) collectMultiSourceCandidates(ctx context.Context, kind, query, altQuery string, year *int) []MatchCandidate {
	queries := ExpandCensoredQueries(query)
	if strings.TrimSpace(altQuery) != "" {
		for _, aq := range ExpandCensoredQueries(altQuery) {
			dup := false
			for _, ex := range queries {
				if strings.EqualFold(ex, aq) {
					dup = true
					break
				}
			}
			if !dup {
				queries = append(queries, aq)
			}
		}
	}
	if len(queries) > 3 {
		queries = queries[:3]
		if altQuery != "" && !hasHan(altQuery) && hasHan(query) {
			queries[2] = altQuery
		}
	}

	seen := map[string]bool{}
	var out []MatchCandidate
	addAll := func(list []MatchCandidate) {
		for _, c := range list {
			k := fmt.Sprintf("%s|%s|%d|%s", c.Source, c.Kind, c.ExternalID, c.ImdbID)
			if !seen[k] {
				seen[k] = true
				out = append(out, c)
			}
		}
	}

	hasTMDB := strings.TrimSpace(s.Cfg.TmdbAPIKey) != ""
	for qi, q := range queries {
		if ctx.Err() != nil {
			break
		}
		if kind == "anime" {
			addAll(s.searchBangumi(ctx, q))
			if hasTMDB {
				addAll(s.searchTMDB(ctx, "tv", q, year))
				if year != nil && len(out) == 0 {
					addAll(s.searchTMDB(ctx, "tv", q, nil))
				}
			}
			if qi == 0 || len(out) == 0 {
				addAll(s.searchDouban(ctx, "anime", q))
			}
		} else {
			if hasTMDB {
				tm := s.searchTMDB(ctx, kind, q, year)
				if len(tm) == 0 && year != nil {
					// Retry TMDB without year filter (regional release dates sometimes differ by 1 year)
					tm = s.searchTMDB(ctx, kind, q, nil)
				}
				addAll(tm)
			}
			// Always query free Douban when TMDB key is missing OR when current TMDB pool lacks a strong match (>= 0.85)
			needDouban := !hasTMDB || qi == 0
			if hasTMDB && len(out) > 0 {
				if _, topScore := PickBestCandidate(query, altQuery, kind, year, out); topScore >= 0.88 {
					needDouban = false
				}
			}
			if needDouban {
				addAll(s.searchDouban(ctx, kind, q))
			}
			// Free IMDb Suggest API for English/ASCII queries when we still lack a strong match
			if !hasHan(q) {
				if winner, topScore := PickBestCandidate(query, altQuery, kind, year, out); winner == nil || topScore < 0.85 || winner.PosterURL == "" {
					addAll(s.searchIMDbSuggest(ctx, kind, q))
				}
			}
			// Free Bangumi fallback for TV when still unmatched
			if kind == "tv" && len(out) == 0 {
				addAll(s.searchBangumi(ctx, q))
			}
		}
		// Early exit once we already have a near-exact high-confidence hit
		if winner, topScore := PickBestCandidate(query, altQuery, kind, year, out); winner != nil && winner.PosterURL != "" && topScore >= 0.92 {
			break
		}
	}
	return out
}

// SearchCandidates returns fuzzy-ranked candidates across TMDB, Douban (free), Bangumi (free), and IMDb (free).
func (s *Scraper) SearchCandidates(ctx context.Context, kind, query string, year *int) []MatchCandidate {
	ids := ExtractExplicitIDs(query)
	var out []MatchCandidate
	if ids.TmdbID > 0 && strings.TrimSpace(s.Cfg.TmdbAPIKey) != "" {
		if c := s.fetchTMDBByID(ctx, kind, ids.TmdbID); c != nil {
			c.Score = 1.2
			out = append(out, *c)
		}
	}
	if ids.BangumiID > 0 {
		if c := s.fetchBangumiByID(ctx, ids.BangumiID); c != nil {
			c.Score = 1.2
			out = append(out, *c)
		}
	}
	if ids.ImdbID != "" || ids.DoubanID > 0 {
		if c, _ := s.SmartMatch(ctx, kind, query, "", year, ids); c != nil {
			return []MatchCandidate{*c}
		}
		return out
	}
	raw := s.collectMultiSourceCandidates(ctx, kind, query, "", year)
	ranked := RankCandidates(query, "", kind, year, raw)
	out = append(out, ranked...)
	if len(out) > 16 {
		out = out[:16]
	}
	return out
}

func (s *Scraper) FetchByExplicitID(ctx context.Context, siteID, remotePath, kind string, tmdbID, bangumiID *int) *db.MediaEnrichment {
	if bangumiID != nil && *bangumiID > 0 {
		if c := s.fetchBangumiByID(ctx, *bangumiID); c != nil {
			return CandidateToEnrichment(siteID, remotePath, *c, nil, nil, true)
		}
	}
	if tmdbID != nil && *tmdbID > 0 && s.Cfg.TmdbAPIKey != "" {
		if c := s.fetchTMDBByID(ctx, kind, *tmdbID); c != nil {
			return CandidateToEnrichment(siteID, remotePath, *c, nil, nil, true)
		}
	}
	return nil
}

func CandidateToEnrichment(siteID, remotePath string, c MatchCandidate, season, ep *int, manualLocked bool) *db.MediaEnrichment {
	var tmdb, bgm *int
	id := c.ExternalID
	if c.Source == "tmdb" {
		tmdb = &id
	} else if c.Source == "bangumi" {
		bgm = &id
	}
	return &db.MediaEnrichment{
		SiteID: siteID, RemotePath: remotePath, Kind: c.Kind,
		Title: c.Title, OriginalTitle: c.OriginalTitle, Year: c.Year, Overview: c.Overview,
		Rating: c.Rating, TmdbID: tmdb, BangumiID: bgm, SeasonNum: season, EpisodeNum: ep,
		PosterURL: c.PosterURL, BackdropURL: c.BackdropURL,
		CastJSON: "[]", Source: c.Source, ManualLocked: manualLocked,
		UpdatedAt: float64(time.Now().Unix()),
	}
}

func (s *Scraper) searchBangumi(ctx context.Context, query string) []MatchCandidate {
	payload, _ := json.Marshal(map[string]any{"keyword": query, "filter": map[string]any{"type": []int{2}}})
	endpoint := strings.TrimRight(s.Cfg.BangumiBase, "/") + "/v0/search/subjects?limit=8"
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(payload))
	if err != nil {
		return nil
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("User-Agent", "OpenListDrive-Glass/1.0")
	resp, err := s.Client.Do(req)
	if err != nil || resp.StatusCode != 200 {
		return nil
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 512*1024))
	var body struct {
		Data []struct {
			ID      int    `json:"id"`
			Name    string `json:"name"`
			NameCN  string `json:"name_cn"`
			Summary string `json:"summary"`
			Date    string `json:"date"`
			Images  struct {
				Large string `json:"large"`
			} `json:"images"`
			Rating struct {
				Score float64 `json:"score"`
			} `json:"rating"`
		} `json:"data"`
	}
	if err := json.Unmarshal(raw, &body); err != nil {
		return nil
	}
	var out []MatchCandidate
	for _, it := range body.Data {
		title := it.NameCN
		if title == "" {
			title = it.Name
		}
		var yr *int
		if len(it.Date) >= 4 {
			if y, err := strconv.Atoi(it.Date[:4]); err == nil {
				yr = &y
			}
		}
		var sc *float64
		if it.Rating.Score > 0 {
			v := it.Rating.Score
			sc = &v
		}
		out = append(out, MatchCandidate{
			Source: "bangumi", ExternalID: it.ID, Kind: "anime",
			Title: title, OriginalTitle: it.Name, Year: yr, Rating: sc,
			Overview: it.Summary, PosterURL: it.Images.Large, BackdropURL: it.Images.Large,
		})
	}
	return out
}

func (s *Scraper) fetchBangumiByID(ctx context.Context, id int) *MatchCandidate {
	u := fmt.Sprintf("%s/v0/subjects/%d", strings.TrimRight(s.Cfg.BangumiBase, "/"), id)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
	if err != nil {
		return nil
	}
	req.Header.Set("User-Agent", "OpenListDrive-Glass/1.0")
	resp, err := s.Client.Do(req)
	if err != nil || resp.StatusCode != 200 {
		return nil
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 512*1024))
	var it struct {
		ID      int    `json:"id"`
		Name    string `json:"name"`
		NameCN  string `json:"name_cn"`
		Summary string `json:"summary"`
		Date    string `json:"date"`
		Images  struct {
			Large string `json:"large"`
		} `json:"images"`
		Rating struct {
			Score float64 `json:"score"`
		} `json:"rating"`
	}
	if err := json.Unmarshal(raw, &it); err != nil || it.ID == 0 {
		return nil
	}
	title := it.NameCN
	if title == "" {
		title = it.Name
	}
	var yr *int
	if len(it.Date) >= 4 {
		if y, err := strconv.Atoi(it.Date[:4]); err == nil {
			yr = &y
		}
	}
	var sc *float64
	if it.Rating.Score > 0 {
		v := it.Rating.Score
		sc = &v
	}
	return &MatchCandidate{
		Source: "bangumi", ExternalID: it.ID, Kind: "anime",
		Title: title, OriginalTitle: it.Name, Year: yr, Rating: sc,
		Overview: it.Summary, PosterURL: it.Images.Large, BackdropURL: it.Images.Large,
	}
}

// BuildTMDBRequest supports BOTH TMDB v3 API Keys (query param `api_key`) AND TMDB v4 Read Access Tokens (Bearer JWT).
func BuildTMDBRequest(ctx context.Context, rawURL, rawKey string) (*http.Request, error) {
	key := strings.TrimSpace(rawKey)
	if strings.HasPrefix(strings.ToLower(key), "bearer ") {
		key = strings.TrimSpace(key[7:])
	}
	isBearer := len(key) > 45 || strings.Contains(key, ".")
	finalURL := rawURL
	if !isBearer && key != "" {
		sep := "?"
		if strings.Contains(finalURL, "?") {
			sep = "&"
		}
		finalURL += sep + "api_key=" + url.QueryEscape(key)
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, finalURL, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", "OpenListDrive-Glass/1.0")
	if isBearer && key != "" {
		req.Header.Set("Authorization", "Bearer "+key)
	}
	return req, nil
}

func (s *Scraper) searchTMDB(ctx context.Context, kind, query string, year *int) []MatchCandidate {
	mediaType := "tv"
	if kind == "movie" {
		mediaType = "movie"
	}
	u := fmt.Sprintf("%s/search/%s?language=zh-CN&query=%s",
		strings.TrimRight(s.Cfg.TmdbAPIBase, "/"), mediaType, url.QueryEscape(query))
	if year != nil && *year > 1900 {
		if mediaType == "movie" {
			u += fmt.Sprintf("&year=%d", *year)
		} else {
			u += fmt.Sprintf("&first_air_date_year=%d", *year)
		}
	}
	req, err := BuildTMDBRequest(ctx, u, s.Cfg.TmdbAPIKey)
	if err != nil {
		return nil
	}
	resp, err := s.Client.Do(req)
	if err != nil || resp.StatusCode != 200 {
		return nil
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 512*1024))
	var body struct {
		Results []struct {
			ID           int     `json:"id"`
			Title        string  `json:"title"`
			Name         string  `json:"name"`
			OrigTitle    string  `json:"original_title"`
			OrigName     string  `json:"original_name"`
			Overview     string  `json:"overview"`
			VoteAverage  float64 `json:"vote_average"`
			ReleaseDate  string  `json:"release_date"`
			FirstAirDate string  `json:"first_air_date"`
			PosterPath   string  `json:"poster_path"`
			BackdropPath string  `json:"backdrop_path"`
		} `json:"results"`
	}
	if err := json.Unmarshal(raw, &body); err != nil {
		return nil
	}
	imgBase := strings.TrimRight(s.Cfg.TmdbImageBase, "/")
	var out []MatchCandidate
	for i, r := range body.Results {
		if i >= 8 {
			break
		}
		title, orig, date := r.Title, r.OrigTitle, r.ReleaseDate
		if mediaType == "tv" {
			title, orig, date = r.Name, r.OrigName, r.FirstAirDate
		}
		var yr *int
		if len(date) >= 4 {
			if y, err := strconv.Atoi(date[:4]); err == nil {
				yr = &y
			}
		}
		var sc *float64
		if r.VoteAverage > 0 {
			v := r.VoteAverage
			sc = &v
		}
		poster, backdrop := "", ""
		if r.PosterPath != "" {
			poster = imgBase + r.PosterPath
		}
		if r.BackdropPath != "" {
			backdrop = strings.Replace(imgBase, "/w500", "/w1280", 1) + r.BackdropPath
		}
		out = append(out, MatchCandidate{
			Source: "tmdb", ExternalID: r.ID, Kind: kind,
			Title: title, OriginalTitle: orig, Year: yr, Rating: sc,
			Overview: r.Overview, PosterURL: poster, BackdropURL: backdrop,
		})
	}
	return out
}

func (s *Scraper) fetchTMDBByID(ctx context.Context, kind string, id int) *MatchCandidate {
	mediaType := "tv"
	if kind == "movie" {
		mediaType = "movie"
	}
	u := fmt.Sprintf("%s/%s/%d?language=zh-CN",
		strings.TrimRight(s.Cfg.TmdbAPIBase, "/"), mediaType, id)
	req, err := BuildTMDBRequest(ctx, u, s.Cfg.TmdbAPIKey)
	if err != nil {
		return nil
	}
	resp, err := s.Client.Do(req)
	if err != nil || resp.StatusCode != 200 {
		return nil
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 512*1024))
	var r struct {
		ID           int     `json:"id"`
		Title        string  `json:"title"`
		Name         string  `json:"name"`
		OrigTitle    string  `json:"original_title"`
		OrigName     string  `json:"original_name"`
		Overview     string  `json:"overview"`
		VoteAverage  float64 `json:"vote_average"`
		ReleaseDate  string  `json:"release_date"`
		FirstAirDate string  `json:"first_air_date"`
		PosterPath   string  `json:"poster_path"`
		BackdropPath string  `json:"backdrop_path"`
	}
	if err := json.Unmarshal(raw, &r); err != nil || r.ID == 0 {
		return nil
	}
	title, orig, date := r.Title, r.OrigTitle, r.ReleaseDate
	if mediaType == "tv" {
		title, orig, date = r.Name, r.OrigName, r.FirstAirDate
	}
	var yr *int
	if len(date) >= 4 {
		if y, err := strconv.Atoi(date[:4]); err == nil {
			yr = &y
		}
	}
	var sc *float64
	if r.VoteAverage > 0 {
		v := r.VoteAverage
		sc = &v
	}
	imgBase := strings.TrimRight(s.Cfg.TmdbImageBase, "/")
	poster, backdrop := "", ""
	if r.PosterPath != "" {
		poster = imgBase + r.PosterPath
	}
	if r.BackdropPath != "" {
		backdrop = strings.Replace(imgBase, "/w500", "/w1280", 1) + r.BackdropPath
	}
	return &MatchCandidate{
		Source: "tmdb", ExternalID: r.ID, Kind: kind,
		Title: title, OriginalTitle: orig, Year: yr, Rating: sc,
		Overview: r.Overview, PosterURL: poster, BackdropURL: backdrop,
	}
}

func BuildKodiNFO(m db.MediaEnrichment) string {
	type nfoDoc struct {
		XMLName       xml.Name
		Title         string   `xml:"title"`
		OriginalTitle string   `xml:"originaltitle,omitempty"`
		Year          *int     `xml:"year,omitempty"`
		Rating        *float64 `xml:"rating,omitempty"`
		Plot          string   `xml:"plot,omitempty"`
		TmdbID        *int     `xml:"tmdbid,omitempty"`
		BangumiID     *int     `xml:"bangumiid,omitempty"`
		Season        *int     `xml:"season,omitempty"`
		Episode       *int     `xml:"episode,omitempty"`
	}
	root := "movie"
	if m.Kind != "movie" {
		root = "episodedetails"
	}
	doc := nfoDoc{
		XMLName: xml.Name{Local: root}, Title: m.Title, OriginalTitle: m.OriginalTitle,
		Year: m.Year, Rating: m.Rating, Plot: m.Overview,
		TmdbID: m.TmdbID, BangumiID: m.BangumiID, Season: m.SeasonNum, Episode: m.EpisodeNum,
	}
	b, _ := xml.MarshalIndent(doc, "", "  ")
	return xml.Header + string(b) + "\n"
}

type nfoUniqueID struct {
	Type    string `xml:"type,attr"`
	Default bool   `xml:"default,attr,omitempty"`
	Value   string `xml:",chardata"`
}

type nfoThumb struct {
	Aspect string `xml:"aspect,attr,omitempty"`
	Value  string `xml:",chardata"`
}

type nfoFanart struct {
	Thumbs []nfoThumb `xml:"thumb"`
}

type nfoActor struct {
	Name  string `xml:"name"`
	Role  string `xml:"role,omitempty"`
	Thumb string `xml:"thumb,omitempty"`
}

// BuildRichSeriesNFO builds a full Kodi / Emby / Jellyfin / Infuse compatible `<tvshow>` or `<movie>` NFO XML
// so other clients & File Management can hydrate all metadata with zero redundant TMDB requests.
func BuildRichSeriesNFO(d *RichSeriesDetails) string {
	if d == nil {
		return ""
	}
	type richSeriesXML struct {
		XMLName       xml.Name
		Title         string        `xml:"title"`
		OriginalTitle string        `xml:"originaltitle,omitempty"`
		Tagline       string        `xml:"tagline,omitempty"`
		Year          *int          `xml:"year,omitempty"`
		Rating        *float64      `xml:"rating,omitempty"`
		Runtime       int           `xml:"runtime,omitempty"`
		Plot          string        `xml:"plot,omitempty"`
		TmdbID        *int          `xml:"tmdbid,omitempty"`
		BangumiID     *int          `xml:"bangumiid,omitempty"`
		UniqueIDs     []nfoUniqueID `xml:"uniqueid,omitempty"`
		Genres        []string      `xml:"genre,omitempty"`
		Thumbs        []nfoThumb    `xml:"thumb,omitempty"`
		Fanart        *nfoFanart    `xml:"fanart,omitempty"`
		Actors        []nfoActor    `xml:"actor,omitempty"`
	}
	root := "tvshow"
	if d.Kind == "movie" {
		root = "movie"
	}
	var uids []nfoUniqueID
	if d.TmdbID != nil && *d.TmdbID > 0 {
		uids = append(uids, nfoUniqueID{Type: "tmdb", Default: true, Value: strconv.Itoa(*d.TmdbID)})
	}
	if d.DoubanID != nil && *d.DoubanID > 0 {
		uids = append(uids, nfoUniqueID{Type: "douban", Default: len(uids) == 0, Value: strconv.Itoa(*d.DoubanID)})
	}
	if d.BangumiID != nil && *d.BangumiID > 0 {
		uids = append(uids, nfoUniqueID{Type: "bangumi", Default: len(uids) == 0, Value: strconv.Itoa(*d.BangumiID)})
	}
	if strings.TrimSpace(d.ImdbID) != "" {
		uids = append(uids, nfoUniqueID{Type: "imdb", Default: len(uids) == 0, Value: strings.TrimSpace(d.ImdbID)})
	}
	var genres []string
	for _, g := range strings.Split(d.Genres, "·") {
		if t := strings.TrimSpace(g); t != "" {
			genres = append(genres, t)
		}
	}
	var thumbs []nfoThumb
	if d.PosterURL != "" {
		thumbs = append(thumbs, nfoThumb{Aspect: "poster", Value: d.PosterURL})
	}
	if d.LogoURL != "" {
		thumbs = append(thumbs, nfoThumb{Aspect: "clearlogo", Value: d.LogoURL})
	}
	var fanart *nfoFanart
	if d.BackdropURL != "" {
		fanart = &nfoFanart{Thumbs: []nfoThumb{{Value: d.BackdropURL}}}
	}
	var actors []nfoActor
	for i, c := range d.Cast {
		if i >= 15 {
			break
		}
		actors = append(actors, nfoActor{Name: c.Name, Role: c.Character, Thumb: c.ProfileURL})
	}
	doc := richSeriesXML{
		XMLName:       xml.Name{Local: root},
		Title:         d.Title,
		OriginalTitle: d.OriginalTitle,
		Tagline:       d.Tagline,
		Year:          d.Year,
		Rating:        d.Rating,
		Runtime:       d.RuntimeMin,
		Plot:          d.Overview,
		TmdbID:        d.TmdbID,
		BangumiID:     d.BangumiID,
		UniqueIDs:     uids,
		Genres:        genres,
		Thumbs:        thumbs,
		Fanart:        fanart,
		Actors:        actors,
	}
	b, _ := xml.MarshalIndent(doc, "", "  ")
	return xml.Header + string(b) + "\n"
}

// BuildRichEpisodeNFO builds a full Kodi / Emby / Jellyfin compatible `<episodedetails>` NFO XML.
func BuildRichEpisodeNFO(showTitle string, showTmdbID, showBgmID *int, ep RichEpisodeDetails) string {
	type richEpXML struct {
		XMLName   xml.Name      `xml:"episodedetails"`
		Title     string        `xml:"title"`
		ShowTitle string        `xml:"showtitle,omitempty"`
		Season    int           `xml:"season"`
		Episode   int           `xml:"episode"`
		Aired     string        `xml:"aired,omitempty"`
		Runtime   int           `xml:"runtime,omitempty"`
		Rating    *float64      `xml:"rating,omitempty"`
		Plot      string        `xml:"plot,omitempty"`
		TmdbID    *int          `xml:"tmdbid,omitempty"`
		BangumiID *int          `xml:"bangumiid,omitempty"`
		UniqueIDs []nfoUniqueID `xml:"uniqueid,omitempty"`
		Thumb     string        `xml:"thumb,omitempty"`
	}
	var uids []nfoUniqueID
	if showTmdbID != nil && *showTmdbID > 0 {
		uids = append(uids, nfoUniqueID{Type: "tmdb", Default: true, Value: strconv.Itoa(*showTmdbID)})
	}
	if showBgmID != nil && *showBgmID > 0 {
		uids = append(uids, nfoUniqueID{Type: "bangumi", Default: len(uids) == 0, Value: strconv.Itoa(*showBgmID)})
	}
	title := strings.TrimSpace(ep.Title)
	if title == "" {
		title = fmt.Sprintf("第 %d 集", ep.EpisodeNum)
	}
	doc := richEpXML{
		Title:     title,
		ShowTitle: showTitle,
		Season:    ep.SeasonNum,
		Episode:   ep.EpisodeNum,
		Aired:     ep.AirDate,
		Runtime:   ep.RuntimeMin,
		Rating:    ep.Rating,
		Plot:      ep.Overview,
		TmdbID:    showTmdbID,
		BangumiID: showBgmID,
		UniqueIDs: uids,
		Thumb:     ep.StillURL,
	}
	b, _ := xml.MarshalIndent(doc, "", "  ")
	return xml.Header + string(b) + "\n"
}

// ParseRichSeriesNFO parses an existing cloud `tvshow.nfo` or `<movie>.nfo` into full RichSeriesDetails
// so other devices hydrate instantly with ZERO TMDB requests.
func ParseRichSeriesNFO(xmlStr, defaultKind string) *RichSeriesDetails {
	if !strings.Contains(xmlStr, "<") {
		return nil
	}
	type inDoc struct {
		Title         string        `xml:"title"`
		OriginalTitle string        `xml:"originaltitle"`
		Tagline       string        `xml:"tagline"`
		Year          int           `xml:"year"`
		Rating        float64       `xml:"rating"`
		Runtime       int           `xml:"runtime"`
		Plot          string        `xml:"plot"`
		TmdbID        int           `xml:"tmdbid"`
		BangumiID     int           `xml:"bangumiid"`
		UniqueIDs     []nfoUniqueID `xml:"uniqueid"`
		Genres        []string      `xml:"genre"`
		Thumbs        []nfoThumb    `xml:"thumb"`
		Fanart        *nfoFanart    `xml:"fanart"`
		Actors        []nfoActor    `xml:"actor"`
	}
	var doc inDoc
	if err := xml.Unmarshal([]byte(xmlStr), &doc); err != nil || strings.TrimSpace(doc.Title) == "" {
		return nil
	}
	tmdbVal := doc.TmdbID
	bgmVal := doc.BangumiID
	doubanVal := 0
	imdbVal := ""
	for _, u := range doc.UniqueIDs {
		t := strings.ToLower(strings.TrimSpace(u.Type))
		switch t {
		case "tmdb":
			if tmdbVal == 0 {
				tmdbVal, _ = strconv.Atoi(strings.TrimSpace(u.Value))
			}
		case "bangumi":
			if bgmVal == 0 {
				bgmVal, _ = strconv.Atoi(strings.TrimSpace(u.Value))
			}
		case "douban":
			if doubanVal == 0 {
				doubanVal, _ = strconv.Atoi(strings.TrimSpace(u.Value))
			}
		case "imdb":
			if imdbVal == "" {
				imdbVal = strings.ToLower(strings.TrimSpace(u.Value))
			}
		}
	}
	var yr, tmdbPtr, bgmPtr, doubanPtr *int
	var rat *float64
	if doc.Year > 1880 {
		v := doc.Year
		yr = &v
	}
	if doc.Rating > 0 {
		v := doc.Rating
		rat = &v
	}
	if tmdbVal > 0 {
		v := tmdbVal
		tmdbPtr = &v
	}
	if bgmVal > 0 {
		v := bgmVal
		bgmPtr = &v
	}
	if doubanVal > 0 {
		v := doubanVal
		doubanPtr = &v
	}
	posterURL, logoURL, backdropURL := "", "", ""
	for _, th := range doc.Thumbs {
		val := strings.TrimSpace(th.Value)
		if val == "" {
			continue
		}
		asp := strings.ToLower(strings.TrimSpace(th.Aspect))
		if asp == "clearlogo" || asp == "logo" {
			if logoURL == "" {
				logoURL = val
			}
		} else if asp == "fanart" || asp == "landscape" {
			if backdropURL == "" {
				backdropURL = val
			}
		} else if posterURL == "" {
			posterURL = val
		}
	}
	if doc.Fanart != nil && backdropURL == "" {
		for _, th := range doc.Fanart.Thumbs {
			if val := strings.TrimSpace(th.Value); val != "" {
				backdropURL = val
				break
			}
		}
	}
	var cast []CastMember
	for _, a := range doc.Actors {
		if strings.TrimSpace(a.Name) == "" {
			continue
		}
		cast = append(cast, CastMember{Name: strings.TrimSpace(a.Name), Character: strings.TrimSpace(a.Role), ProfileURL: strings.TrimSpace(a.Thumb)})
	}
	var gClean []string
	for _, g := range doc.Genres {
		if t := strings.TrimSpace(g); t != "" {
			gClean = append(gClean, t)
		}
	}
	return &RichSeriesDetails{
		Kind:          defaultKind,
		Title:         strings.TrimSpace(doc.Title),
		OriginalTitle: strings.TrimSpace(doc.OriginalTitle),
		Tagline:       strings.TrimSpace(doc.Tagline),
		Year:          yr,
		Overview:      strings.TrimSpace(doc.Plot),
		Rating:        rat,
		RuntimeMin:    doc.Runtime,
		TmdbID:        tmdbPtr,
		BangumiID:     bgmPtr,
		DoubanID:      doubanPtr,
		ImdbID:        imdbVal,
		PosterURL:     posterURL,
		BackdropURL:   backdropURL,
		LogoURL:       logoURL,
		Genres:        strings.Join(gClean, " · "),
		Cast:          cast,
		Source:        "cloud_nfo",
	}
}

// ParseRichEpisodeNFO parses an existing cloud `<episode>.nfo` into RichEpisodeDetails + parent show IDs.
func ParseRichEpisodeNFO(xmlStr string) (ep *RichEpisodeDetails, showTitle string, tmdbID *int, bgmID *int) {
	if !strings.Contains(xmlStr, "<") {
		return nil, "", nil, nil
	}
	type inEp struct {
		Title     string        `xml:"title"`
		ShowTitle string        `xml:"showtitle"`
		Season    int           `xml:"season"`
		Episode   int           `xml:"episode"`
		Aired     string        `xml:"aired"`
		Runtime   int           `xml:"runtime"`
		Rating    float64       `xml:"rating"`
		Plot      string        `xml:"plot"`
		TmdbID    int           `xml:"tmdbid"`
		BangumiID int           `xml:"bangumiid"`
		UniqueIDs []nfoUniqueID `xml:"uniqueid"`
		Thumb     string        `xml:"thumb"`
	}
	var doc inEp
	if err := xml.Unmarshal([]byte(xmlStr), &doc); err != nil {
		return nil, "", nil, nil
	}
	if strings.TrimSpace(doc.Title) == "" && doc.Episode == 0 {
		return nil, "", nil, nil
	}
	tv, bv := doc.TmdbID, doc.BangumiID
	for _, u := range doc.UniqueIDs {
		t := strings.ToLower(strings.TrimSpace(u.Type))
		if t == "tmdb" && tv == 0 {
			tv, _ = strconv.Atoi(strings.TrimSpace(u.Value))
		} else if t == "bangumi" && bv == 0 {
			bv, _ = strconv.Atoi(strings.TrimSpace(u.Value))
		}
	}
	if tv > 0 {
		v := tv
		tmdbID = &v
	}
	if bv > 0 {
		v := bv
		bgmID = &v
	}
	var rat *float64
	if doc.Rating > 0 {
		v := doc.Rating
		rat = &v
	}
	return &RichEpisodeDetails{
		SeasonNum:  doc.Season,
		EpisodeNum: doc.Episode,
		Title:      strings.TrimSpace(doc.Title),
		Overview:   strings.TrimSpace(doc.Plot),
		StillURL:   strings.TrimSpace(doc.Thumb),
		AirDate:    strings.TrimSpace(doc.Aired),
		RuntimeMin: doc.Runtime,
		Rating:     rat,
	}, strings.TrimSpace(doc.ShowTitle), tmdbID, bgmID
}
