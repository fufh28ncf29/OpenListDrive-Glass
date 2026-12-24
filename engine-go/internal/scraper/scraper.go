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
// Policy: `video_personal` NEVER hits TMDB/Bangumi; `movie`/`tv`/`anime` uses TMDB + Bangumi (no API key needed)
// and generates Kodi/Emby-compatible `.nfo` for default cloud write-back.

type Config struct {
	TmdbAPIKey    string `json:"tmdb_api_key"`
	TmdbAPIBase   string `json:"tmdb_api_base"`
	TmdbImageBase string `json:"tmdb_image_base"`
	BangumiBase   string `json:"bangumi_base"`
}

type ParsedTitle struct {
	CleanTitle string
	Year       *int
	Season     *int
	Episode    *int
}

var (
	seRx    = regexp.MustCompile(`(?i)\bS(\d{1,2})[ ._-]?E(\d{1,3})\b`)
	yearRx  = regexp.MustCompile(`\b(19\d{2}|20\d{2})\b`)
	noiseRx = regexp.MustCompile(`(?i)(\[[^\]]*\]|【[^】]*】|\([^)]*\)|\b(2160p|4k|1080p|720p|remux|bluray|web-dl|hevc|x265|x264|hdr10|10bit|dv|atmos)\b)`)
)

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
		if m[0] < cut {
			cut = m[0]
		}
	}
	if matches := yearRx.FindAllStringSubmatchIndex(stem, -1); len(matches) > 0 {
		last := matches[len(matches)-1]
		y, _ := strconv.Atoi(stem[last[2]:last[3]])
		out.Year = &y
		if out.Season == nil && last[0] < cut {
			cut = last[0]
		}
	}
	clean := noiseRx.ReplaceAllString(stem[:cut], " ")
	clean = strings.NewReplacer(".", " ", "_", " ").Replace(clean)
	clean = strings.Trim(strings.Join(strings.Fields(clean), " "), " -—·")
	if clean == "" {
		clean = stem
	}
	out.CleanTitle = clean
	return out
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

func (s *Scraper) ScrapeOne(ctx context.Context, siteID, remotePath, fileName, kind string) *db.MediaEnrichment {
	parsed := ParseVideoTitle(fileName)
	now := float64(time.Now().Unix())
	// Personal/self-shot videos NEVER call external scraping APIs
	if kind != "movie" && kind != "tv" && kind != "anime" {
		return &db.MediaEnrichment{
			SiteID: siteID, RemotePath: remotePath, Kind: "video_personal",
			Title: parsed.CleanTitle, Year: parsed.Year, SeasonNum: parsed.Season, EpisodeNum: parsed.Episode,
			CastJSON: "[]", Source: "local_index", UpdatedAt: now,
		}
	}

	var res *db.MediaEnrichment
	if kind == "anime" {
		res = s.queryBangumi(ctx, siteID, remotePath, parsed)
	}
	if res == nil && s.Cfg.TmdbAPIKey != "" {
		res = s.queryTMDB(ctx, siteID, remotePath, kind, parsed)
	}
	if res == nil && kind != "anime" {
		res = s.queryBangumi(ctx, siteID, remotePath, parsed)
	}
	if res == nil {
		return &db.MediaEnrichment{
			SiteID: siteID, RemotePath: remotePath, Kind: kind,
			Title: parsed.CleanTitle, Year: parsed.Year, SeasonNum: parsed.Season, EpisodeNum: parsed.Episode,
			CastJSON: "[]", Source: "filename", UpdatedAt: now,
		}
	}
	return res
}

func (s *Scraper) queryBangumi(ctx context.Context, siteID, remotePath string, p ParsedTitle) *db.MediaEnrichment {
	payload, _ := json.Marshal(map[string]any{
		"keyword": p.CleanTitle,
		"filter":  map[string]any{"type": []int{2}},
	})
	endpoint := strings.TrimRight(s.Cfg.BangumiBase, "/") + "/v0/search/subjects?limit=2"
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
	if err := json.Unmarshal(raw, &body); err != nil || len(body.Data) == 0 {
		return nil
	}
	first := body.Data[0]
	title := first.NameCN
	if title == "" {
		title = first.Name
	}
	var yr *int
	if len(first.Date) >= 4 {
		if y, err := strconv.Atoi(first.Date[:4]); err == nil {
			yr = &y
		}
	}
	var score *float64
	if first.Rating.Score > 0 {
		sc := first.Rating.Score
		score = &sc
	}
	id := first.ID
	return &db.MediaEnrichment{
		SiteID: siteID, RemotePath: remotePath, Kind: "anime",
		Title: title, OriginalTitle: first.Name, Year: yr, Overview: first.Summary,
		Rating: score, BangumiID: &id, SeasonNum: p.Season, EpisodeNum: p.Episode,
		PosterURL: first.Images.Large, BackdropURL: first.Images.Large,
		CastJSON: "[]", Source: "bangumi", UpdatedAt: float64(time.Now().Unix()),
	}
}

func (s *Scraper) queryTMDB(ctx context.Context, siteID, remotePath, kind string, p ParsedTitle) *db.MediaEnrichment {
	mediaType := "tv"
	if kind == "movie" {
		mediaType = "movie"
	}
	u := fmt.Sprintf("%s/search/%s?api_key=%s&language=zh-CN&query=%s",
		strings.TrimRight(s.Cfg.TmdbAPIBase, "/"), mediaType,
		url.QueryEscape(s.Cfg.TmdbAPIKey), url.QueryEscape(p.CleanTitle))
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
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
	if err := json.Unmarshal(raw, &body); err != nil || len(body.Results) == 0 {
		return nil
	}
	r := body.Results[0]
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
	var score *float64
	if r.VoteAverage > 0 {
		sc := r.VoteAverage
		score = &sc
	}
	imgBase := strings.TrimRight(s.Cfg.TmdbImageBase, "/")
	poster, backdrop := "", ""
	if r.PosterPath != "" {
		poster = imgBase + r.PosterPath
	}
	if r.BackdropPath != "" {
		backdrop = strings.Replace(imgBase, "/w500", "/w1280", 1) + r.BackdropPath
	}
	id := r.ID
	return &db.MediaEnrichment{
		SiteID: siteID, RemotePath: remotePath, Kind: kind,
		Title: title, OriginalTitle: orig, Year: yr, Overview: r.Overview,
		Rating: score, TmdbID: &id, SeasonNum: p.Season, EpisodeNum: p.Episode,
		PosterURL: poster, BackdropURL: backdrop,
		CastJSON: "[]", Source: "tmdb", UpdatedAt: float64(time.Now().Unix()),
	}
}

// BuildKodiNFO serializes standard Kodi/Emby XML `.nfo` for cloud write-back.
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
