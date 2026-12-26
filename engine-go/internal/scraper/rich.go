package scraper

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"
)

// CastMember represents an actor/director entry for the Infuse/Tsukimi Cast & Crew strip.
type CastMember struct {
	Name       string `json:"name"`
	Character  string `json:"character"`
	ProfileURL string `json:"profile_url"`
}

// RichSeriesDetails holds full Infuse / Tsukimi / Emby-grade series or movie metadata:
// ClearLogo PNG, high-res 16:9 backdrop, 2:3 poster, tagline, runtime, genres, cast & crew.
type RichSeriesDetails struct {
	Kind          string       `json:"kind"`
	Title         string       `json:"title"`
	OriginalTitle string       `json:"original_title"`
	Tagline       string       `json:"tagline"`
	Year          *int         `json:"year,omitempty"`
	Overview      string       `json:"overview"`
	Rating        *float64     `json:"rating,omitempty"`
	RuntimeMin    int          `json:"runtime_min"`
	TmdbID        *int         `json:"tmdb_id,omitempty"`
	BangumiID     *int         `json:"bangumi_id,omitempty"`
	DoubanID      *int         `json:"douban_id,omitempty"`
	ImdbID        string       `json:"imdb_id,omitempty"`
	PosterURL     string       `json:"poster_url"`
	BackdropURL   string       `json:"backdrop_url"`
	LogoURL       string       `json:"logo_url"`
	Genres        string       `json:"genres"`
	Cast          []CastMember `json:"cast"`
	SeasonsCount  int          `json:"seasons_count"`
	Source        string       `json:"source"`
}

// RichEpisodeDetails holds per-episode 16:9 still, title, plot, air date & runtime from TMDB / Bangumi.
type RichEpisodeDetails struct {
	SeasonNum  int      `json:"season_num"`
	EpisodeNum int      `json:"episode_num"`
	Title      string   `json:"title"`
	Overview   string   `json:"overview"`
	StillURL   string   `json:"still_url"`
	AirDate    string   `json:"air_date"`
	RuntimeMin int      `json:"runtime_min"`
	Rating     *float64 `json:"rating,omitempty"`
}

func (s *Scraper) imgURL(size, filePath string) string {
	p := strings.TrimSpace(filePath)
	if p == "" {
		return ""
	}
	if strings.HasPrefix(p, "http://") || strings.HasPrefix(p, "https://") {
		return p
	}
	base := strings.TrimRight(s.Cfg.TmdbImageBase, "/")
	if base == "" {
		base = "https://image.tmdb.org/t/p/w500"
	}
	// Replace trailing /w500 or /original with requested size
	if idx := strings.LastIndex(base, "/t/p/"); idx >= 0 {
		base = base[:idx+5] + size
	}
	if !strings.HasPrefix(p, "/") {
		p = "/" + p
	}
	return base + p
}

// TestTMDB validates TMDB v3 API Key or v4 Read Access Token connectivity and returns human-readable Chinese status.
func (s *Scraper) TestTMDB(ctx context.Context) (bool, int, string) {
	if strings.TrimSpace(s.Cfg.TmdbAPIKey) == "" {
		return false, 0, "未填写 TMDB API Key / Read Access Token（番剧 Bangumi 免 Key）"
	}
	u := strings.TrimRight(s.Cfg.TmdbAPIBase, "/") + "/configuration"
	req, err := BuildTMDBRequest(ctx, u, s.Cfg.TmdbAPIKey)
	if err != nil {
		return false, 0, "无效的 TMDB 地址：" + err.Error()
	}
	c := &http.Client{Timeout: 10 * time.Second}
	resp, err := c.Do(req)
	if err != nil {
		return false, 0, fmt.Sprintf("连接 TMDB 失败或超时（%s）：国内网络请开启系统代理或在设置中填写 TMDB 反代地址", s.Cfg.TmdbAPIBase)
	}
	defer resp.Body.Close()
	if resp.StatusCode >= 200 && resp.StatusCode < 300 {
		k := strings.TrimSpace(strings.TrimPrefix(strings.TrimPrefix(s.Cfg.TmdbAPIKey, "Bearer "), "bearer "))
		mode := "v3 API Key"
		if len(k) > 45 || strings.Contains(k, ".") {
			mode = "v4 Read Access Token"
		}
		return true, resp.StatusCode, fmt.Sprintf("TMDB 连接成功（%s 有效）", mode)
	}
	if resp.StatusCode == 401 {
		return false, 401, "TMDB 认证失败 (HTTP 401)：请检查 v3 API Key 或 v4 Read Access Token 是否正确"
	}
	return false, resp.StatusCode, fmt.Sprintf("TMDB 返回异常状态码 HTTP %d", resp.StatusCode)
}

// FetchRichTMDBDetails pulls complete Series/Movie details + Credits + ClearLogo + Backdrop in ONE TMDB request.
func (s *Scraper) FetchRichTMDBDetails(ctx context.Context, kind string, id int) (*RichSeriesDetails, error) {
	if id <= 0 || strings.TrimSpace(s.Cfg.TmdbAPIKey) == "" {
		return nil, fmt.Errorf("missing tmdb id or key")
	}
	mediaType := "tv"
	if kind == "movie" {
		mediaType = "movie"
	}
	u := fmt.Sprintf("%s/%s/%d?language=zh-CN&append_to_response=credits,images&include_image_language=zh,zh-CN,en,null",
		strings.TrimRight(s.Cfg.TmdbAPIBase, "/"), mediaType, id)
	req, err := BuildTMDBRequest(ctx, u, s.Cfg.TmdbAPIKey)
	if err != nil {
		return nil, err
	}
	resp, err := s.Client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return nil, fmt.Errorf("tmdb details HTTP %d", resp.StatusCode)
	}
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 2<<20))
	var doc struct {
		ID               int     `json:"id"`
		Title            string  `json:"title"`
		Name             string  `json:"name"`
		OrigTitle        string  `json:"original_title"`
		OrigName         string  `json:"original_name"`
		Tagline          string  `json:"tagline"`
		Overview         string  `json:"overview"`
		VoteAverage      float64 `json:"vote_average"`
		ReleaseDate      string  `json:"release_date"`
		FirstAirDate     string  `json:"first_air_date"`
		Runtime          int     `json:"runtime"`
		EpisodeRunTime   []int   `json:"episode_run_time"`
		NumberOfSeasons  int     `json:"number_of_seasons"`
		PosterPath       string  `json:"poster_path"`
		BackdropPath     string  `json:"backdrop_path"`
		Genres           []struct {
			Name string `json:"name"`
		} `json:"genres"`
		Credits struct {
			Cast []struct {
				Name        string `json:"name"`
				Character   string `json:"character"`
				ProfilePath string `json:"profile_path"`
			} `json:"cast"`
		} `json:"credits"`
		Images struct {
			Logos []struct {
				FilePath string `json:"file_path"`
				Iso6391  string `json:"iso_639_1"`
				Width    int    `json:"width"`
			} `json:"logos"`
		} `json:"images"`
	}
	if err := json.Unmarshal(raw, &doc); err != nil || doc.ID == 0 {
		return nil, fmt.Errorf("decode tmdb details failed")
	}

	title, orig, date := doc.Title, doc.OrigTitle, doc.ReleaseDate
	runtime := doc.Runtime
	if mediaType == "tv" {
		title, orig, date = doc.Name, doc.OrigName, doc.FirstAirDate
		if runtime == 0 && len(doc.EpisodeRunTime) > 0 {
			runtime = doc.EpisodeRunTime[0]
		}
	}
	var yr *int
	if len(date) >= 4 {
		if y, err := strconv.Atoi(date[:4]); err == nil && y > 1880 {
			yr = &y
		}
	}
	var rat *float64
	if doc.VoteAverage > 0 {
		v := doc.VoteAverage
		rat = &v
	}
	var gNames []string
	for _, g := range doc.Genres {
		if strings.TrimSpace(g.Name) != "" {
			gNames = append(gNames, strings.TrimSpace(g.Name))
		}
	}

	// Pick best ClearLogo PNG (prefer zh -> en -> any non-svg PNG)
	logoPath := ""
	for _, prefLang := range []string{"zh", "en", ""} {
		for _, lg := range doc.Images.Logos {
			fp := strings.TrimSpace(lg.FilePath)
			if fp == "" || strings.HasSuffix(strings.ToLower(fp), ".svg") {
				continue
			}
			if prefLang == "" || strings.EqualFold(lg.Iso6391, prefLang) {
				logoPath = fp
				break
			}
		}
		if logoPath != "" {
			break
		}
	}

	var cast []CastMember
	for i, c := range doc.Credits.Cast {
		if i >= 18 {
			break
		}
		if strings.TrimSpace(c.Name) == "" {
			continue
		}
		cast = append(cast, CastMember{
			Name:       c.Name,
			Character:  c.Character,
			ProfileURL: s.imgURL("w185", c.ProfilePath),
		})
	}

	tmdbID := doc.ID
	return &RichSeriesDetails{
		Kind:          kind,
		Title:         title,
		OriginalTitle: orig,
		Tagline:       doc.Tagline,
		Year:          yr,
		Overview:      doc.Overview,
		Rating:        rat,
		RuntimeMin:    runtime,
		TmdbID:        &tmdbID,
		PosterURL:     s.imgURL("w500", doc.PosterPath),
		BackdropURL:   s.imgURL("w1280", doc.BackdropPath),
		LogoURL:       s.imgURL("w500", logoPath),
		Genres:        strings.Join(gNames, " · "),
		Cast:          cast,
		SeasonsCount:  doc.NumberOfSeasons,
		Source:        "tmdb",
	}, nil
}

// FetchTMDBSeasonEpisodes fetches every episode's 16:9 still, Chinese title, overview, air date & runtime in 1 call!
func (s *Scraper) FetchTMDBSeasonEpisodes(ctx context.Context, tmdbID, seasonNum int) ([]RichEpisodeDetails, error) {
	if tmdbID <= 0 || seasonNum < 0 || strings.TrimSpace(s.Cfg.TmdbAPIKey) == "" {
		return nil, nil
	}
	u := fmt.Sprintf("%s/tv/%d/season/%d?language=zh-CN",
		strings.TrimRight(s.Cfg.TmdbAPIBase, "/"), tmdbID, seasonNum)
	req, err := BuildTMDBRequest(ctx, u, s.Cfg.TmdbAPIKey)
	if err != nil {
		return nil, err
	}
	resp, err := s.Client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return nil, fmt.Errorf("tmdb season HTTP %d", resp.StatusCode)
	}
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 2<<20))
	var doc struct {
		Episodes []struct {
			EpisodeNumber int     `json:"episode_number"`
			SeasonNumber  int     `json:"season_number"`
			Name          string  `json:"name"`
			Overview      string  `json:"overview"`
			StillPath     string  `json:"still_path"`
			AirDate       string  `json:"air_date"`
			Runtime       int     `json:"runtime"`
			VoteAverage   float64 `json:"vote_average"`
		} `json:"episodes"`
	}
	if err := json.Unmarshal(raw, &doc); err != nil {
		return nil, err
	}
	out := make([]RichEpisodeDetails, 0, len(doc.Episodes))
	for _, ep := range doc.Episodes {
		var rat *float64
		if ep.VoteAverage > 0 {
			v := ep.VoteAverage
			rat = &v
		}
		sn := ep.SeasonNumber
		if sn == 0 {
			sn = seasonNum
		}
		out = append(out, RichEpisodeDetails{
			SeasonNum:  sn,
			EpisodeNum: ep.EpisodeNumber,
			Title:      ep.Name,
			Overview:   ep.Overview,
			StillURL:   s.imgURL("w500", ep.StillPath),
			AirDate:    ep.AirDate,
			RuntimeMin: ep.Runtime,
			Rating:     rat,
		})
	}
	return out, nil
}

// FetchRichBangumiDetails fetches Bangumi anime metadata + characters + episodes (free, zero API key required!).
func (s *Scraper) FetchRichBangumiDetails(ctx context.Context, subjectID int) (*RichSeriesDetails, []RichEpisodeDetails, error) {
	cand := s.fetchBangumiByID(ctx, subjectID)
	if cand == nil {
		return nil, nil, fmt.Errorf("bangumi subject %d not found", subjectID)
	}
	bgmID := subjectID
	details := &RichSeriesDetails{
		Kind:          "anime",
		Title:         cand.Title,
		OriginalTitle: cand.OriginalTitle,
		Year:          cand.Year,
		Overview:      cand.Overview,
		Rating:        cand.Rating,
		BangumiID:     &bgmID,
		PosterURL:     cand.PosterURL,
		BackdropURL:   cand.BackdropURL,
		Source:        "bangumi",
	}

	// Fetch characters (Cast strip)
	charURL := fmt.Sprintf("%s/v0/subjects/%d/characters", strings.TrimRight(s.Cfg.BangumiBase, "/"), subjectID)
	if req, err := http.NewRequestWithContext(ctx, http.MethodGet, charURL, nil); err == nil {
		req.Header.Set("User-Agent", "OpenListDrive-Glass/1.0")
		if resp, err := s.Client.Do(req); err == nil && resp.StatusCode == 200 {
			raw, _ := io.ReadAll(io.LimitReader(resp.Body, 512*1024))
			resp.Body.Close()
			var chars []struct {
				Name   string `json:"name"`
				Images struct {
					Medium string `json:"medium"`
					Grid   string `json:"grid"`
				} `json:"images"`
				Actors []struct {
					Name   string `json:"name"`
					Images struct {
						Medium string `json:"medium"`
					} `json:"images"`
				} `json:"actors"`
			}
			if json.Unmarshal(raw, &chars) == nil {
				for i, ch := range chars {
					if i >= 16 {
						break
					}
					actorName := ch.Name
					role := "角色"
					pic := ch.Images.Medium
					if len(ch.Actors) > 0 && ch.Actors[0].Name != "" {
						actorName = ch.Actors[0].Name
						role = ch.Name
						if ch.Actors[0].Images.Medium != "" {
							pic = ch.Actors[0].Images.Medium
						}
					}
					details.Cast = append(details.Cast, CastMember{Name: actorName, Character: role, ProfileURL: pic})
				}
			}
		} else if resp != nil {
			resp.Body.Close()
		}
	}

	// Fetch episodes
	var eps []RichEpisodeDetails
	epURL := fmt.Sprintf("%s/v0/episodes?subject_id=%d&type=0&limit=100", strings.TrimRight(s.Cfg.BangumiBase, "/"), subjectID)
	if req, err := http.NewRequestWithContext(ctx, http.MethodGet, epURL, nil); err == nil {
		req.Header.Set("User-Agent", "OpenListDrive-Glass/1.0")
		if resp, err := s.Client.Do(req); err == nil && resp.StatusCode == 200 {
			raw, _ := io.ReadAll(io.LimitReader(resp.Body, 512*1024))
			resp.Body.Close()
			var epDoc struct {
				Data []struct {
					Sort    float64 `json:"sort"`
					Ep      float64 `json:"ep"`
					Name    string  `json:"name"`
					NameCN  string  `json:"name_cn"`
					Desc    string  `json:"desc"`
					AirDate string  `json:"airdate"`
				} `json:"data"`
			}
			if json.Unmarshal(raw, &epDoc) == nil {
				for _, e := range epDoc.Data {
					num := int(e.Ep)
					if num <= 0 {
						num = int(e.Sort)
					}
					if num <= 0 {
						continue
					}
					t := strings.TrimSpace(e.NameCN)
					if t == "" {
						t = strings.TrimSpace(e.Name)
					}
					eps = append(eps, RichEpisodeDetails{
						SeasonNum:  1,
						EpisodeNum: num,
						Title:      t,
						Overview:   e.Desc,
						AirDate:    e.AirDate,
					})
				}
			}
		} else if resp != nil {
			resp.Body.Close()
		}
	}
	return details, eps, nil
}
