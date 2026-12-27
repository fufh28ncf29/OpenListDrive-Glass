// Free, Zero-API-Key Cinema Scrapers:
// 1. Douban (`movie.douban.com/j/subject_suggest` + `m.douban.com/rexxar/api/v2` + HTML JSON-LD fallback)
//    - Excellent Chinese substring/fuzzy search (resolves censored cloud-drive names like `球大战` -> `星球大战`,
//      `瑞克和莫` -> `瑞克和莫蒂` immediately!) and extracts IMDb `tt...` IDs for seamless TMDB bridging.
// 2. IMDb Public Suggest API (`v3.sg.media-imdb.com/suggestion/<first>/<query>.json`)
//    - Suggestion search and exact title-page JSON-LD, without a user API key.
// 3. TMDB External-ID Bridge (`/find/<imdb_id>?external_source=imdb_id`)
//    - Bridges Douban/IMDb hits straight into TMDB when TMDB API key is configured for 4K ClearLogos & episode stills!
package scraper

import (
	"context"
	"encoding/json"
	"fmt"
	"html"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
)

const (
	defaultDoubanBase       = "https://movie.douban.com"
	defaultDoubanMobileBase = "https://m.douban.com"
	defaultImdbSuggestBase  = "https://v3.sg.media-imdb.com"
	scraperBrowserUA        = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
	scraperMobileUA         = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
)

var (
	jsonLDRx    = regexp.MustCompile(`(?is)<script[^>]*type\s*=\s*["']application/ld\+json["'][^>]*>(.*?)</script>`)
	imdbTitleID  = regexp.MustCompile(`^tt[0-9]{6,12}$`)
	imdbInlineRx = regexp.MustCompile(`(?i)IMDb[^t]{0,32}(tt\d{6,9})`)
	digitRunRx  = regexp.MustCompile(`\d+`)
)

func (s *Scraper) doubanBase() string {
	if strings.TrimSpace(s.Cfg.DoubanBase) != "" {
		return strings.TrimRight(strings.TrimSpace(s.Cfg.DoubanBase), "/")
	}
	return defaultDoubanBase
}

func (s *Scraper) doubanMobileBase() string {
	if strings.TrimSpace(s.Cfg.DoubanMobileBase) != "" {
		return strings.TrimRight(strings.TrimSpace(s.Cfg.DoubanMobileBase), "/")
	}
	return defaultDoubanMobileBase
}

func (s *Scraper) imdbBase() string {
	if strings.TrimSpace(s.Cfg.ImdbBase) != "" {
		return strings.TrimRight(strings.TrimSpace(s.Cfg.ImdbBase), "/")
	}
	return defaultImdbSuggestBase
}

// searchDouban queries Douban's free, zero-API-key `subject_suggest` autocomplete endpoint.
// Douban excels at Chinese partial/censored queries (e.g. "球大战" -> "星球大战", "瑞克和莫" -> "瑞克和莫蒂").
func (s *Scraper) searchDouban(ctx context.Context, wantKind, query string) []MatchCandidate {
	q := strings.TrimSpace(query)
	if q == "" {
		return nil
	}
	endpoint := fmt.Sprintf("%s/j/subject_suggest?q=%s", s.doubanBase(), url.QueryEscape(q))
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return nil
	}
	req.Header.Set("User-Agent", scraperBrowserUA)
	req.Header.Set("Referer", "https://movie.douban.com/")
	req.Header.Set("Accept", "application/json, text/plain, */*")

	resp, err := s.Client.Do(req)
	if err != nil || resp.StatusCode != http.StatusOK {
		if resp != nil {
			resp.Body.Close()
		}
		return nil
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 512*1024))

	var items []struct {
		ID       string `json:"id"`
		Title    string `json:"title"`
		SubTitle string `json:"sub_title"`
		Year     string `json:"year"`
		Type     string `json:"type"`
		Episode  string `json:"episode"`
		Img      string `json:"img"`
	}
	if err := json.Unmarshal(raw, &items); err != nil {
		return nil
	}

	out := make([]MatchCandidate, 0, len(items))
	for i, it := range items {
		if i >= 10 {
			break
		}
		t := strings.ToLower(strings.TrimSpace(it.Type))
		if t != "" && t != "movie" && t != "tv" {
			continue // skip celebrity/book entries
		}
		idNum, err := strconv.Atoi(strings.TrimSpace(it.ID))
		if err != nil || idNum <= 0 {
			continue
		}
		kind := "movie"
		if t == "tv" || strings.TrimSpace(it.Episode) != "" {
			if wantKind == "anime" {
				kind = "anime"
			} else {
				kind = "tv"
			}
		}
		var yr *int
		if len(it.Year) >= 4 {
			if y, err := strconv.Atoi(it.Year[:4]); err == nil && y > 1880 {
				yr = &y
			}
		}
		out = append(out, MatchCandidate{
			Source:        "douban",
			ExternalID:    idNum,
			Kind:          kind,
			Title:         strings.TrimSpace(html.UnescapeString(it.Title)),
			OriginalTitle: strings.TrimSpace(html.UnescapeString(it.SubTitle)),
			Year:          yr,
			PosterURL:     strings.TrimSpace(it.Img),
			BackdropURL:   strings.TrimSpace(it.Img),
		})
	}
	return out
}

// FetchRichDoubanDetails retrieves full metadata (title, original title, rating, overview, genres, cast, poster,
// AND IMDb ID when present) using Douban's free mobile Rexxar API with web JSON-LD HTML fallback.
func (s *Scraper) FetchRichDoubanDetails(ctx context.Context, wantKind string, subjectID int) (*RichSeriesDetails, error) {
	if subjectID <= 0 {
		return nil, fmt.Errorf("invalid douban subject id")
	}

	// Tier 1: Douban mobile Rexxar JSON API (fast, rich cast/rating/poster/imdb)
	rexxarKinds := []string{"movie", "tv"}
	if wantKind == "tv" || wantKind == "anime" {
		rexxarKinds = []string{"tv", "movie"}
	}
	for _, rk := range rexxarKinds {
		if d := s.fetchDoubanRexxar(ctx, rk, wantKind, subjectID); d != nil {
			// If Rexxar didn't include IMDb ID, opportunistically inspect web HTML for IMDb bridging only if needed
			return d, nil
		}
	}

	// Tier 2: Web subject page Schema.org JSON-LD + inline IMDb ID extraction
	if d := s.fetchDoubanSubjectHTML(ctx, wantKind, subjectID); d != nil {
		return d, nil
	}
	return nil, fmt.Errorf("douban subject %d unavailable", subjectID)
}

func (s *Scraper) fetchDoubanRexxar(ctx context.Context, endpointKind, wantKind string, subjectID int) *RichSeriesDetails {
	u := fmt.Sprintf("%s/rexxar/api/v2/%s/%d", s.doubanMobileBase(), endpointKind, subjectID)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
	if err != nil {
		return nil
	}
	req.Header.Set("User-Agent", scraperMobileUA)
	req.Header.Set("Referer", fmt.Sprintf("https://m.douban.com/movie/subject/%d/", subjectID))
	req.Header.Set("Accept", "application/json")

	resp, err := s.Client.Do(req)
	if err != nil || resp.StatusCode != http.StatusOK {
		if resp != nil {
			resp.Body.Close()
		}
		return nil
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))

	var doc struct {
		ID            string   `json:"id"`
		Title         string   `json:"title"`
		OriginalTitle string   `json:"original_title"`
		Year          string   `json:"year"`
		Intro         string   `json:"intro"`
		Type          string   `json:"type"`
		IsTV          bool     `json:"is_tv"`
		Genres        []string `json:"genres"`
		Durations     []string `json:"durations"`
		EpisodesCount int      `json:"episodes_count"`
		Imdb          string   `json:"imdb"`
		Rating        struct {
			Value float64 `json:"value"`
		} `json:"rating"`
		Pic struct {
			Large  string `json:"large"`
			Normal string `json:"normal"`
		} `json:"pic"`
		CoverURL  string `json:"cover_url"`
		Directors []struct {
			Name   string `json:"name"`
			Avatar struct {
				Normal string `json:"normal"`
				Large  string `json:"large"`
			} `json:"avatar"`
		} `json:"directors"`
		Actors []struct {
			Name   string `json:"name"`
			Roles  []string `json:"roles"`
			Avatar struct {
				Normal string `json:"normal"`
				Large  string `json:"large"`
			} `json:"avatar"`
		} `json:"actors"`
	}
	if err := json.Unmarshal(raw, &doc); err != nil || strings.TrimSpace(doc.Title) == "" {
		return nil
	}

	kind := wantKind
	if kind == "" {
		if doc.IsTV || doc.Type == "tv" || doc.EpisodesCount > 1 {
			kind = "tv"
		} else {
			kind = "movie"
		}
	}
	var yr *int
	if len(doc.Year) >= 4 {
		if y, err := strconv.Atoi(doc.Year[:4]); err == nil && y > 1880 {
			yr = &y
		}
	}
	var rat *float64
	if doc.Rating.Value > 0 {
		v := doc.Rating.Value
		rat = &v
	}
	runtimeMin := 0
	if len(doc.Durations) > 0 {
		if m := digitRunRx.FindString(doc.Durations[0]); m != "" {
			runtimeMin, _ = strconv.Atoi(m)
		}
	}
	poster := strings.TrimSpace(doc.Pic.Large)
	if poster == "" {
		poster = strings.TrimSpace(doc.Pic.Normal)
	}
	if poster == "" {
		poster = strings.TrimSpace(doc.CoverURL)
	}

	var cast []CastMember
	for i, d := range doc.Directors {
		if i >= 3 || strings.TrimSpace(d.Name) == "" {
			break
		}
		av := d.Avatar.Normal
		if av == "" {
			av = d.Avatar.Large
		}
		cast = append(cast, CastMember{Name: d.Name, Character: "导演", ProfileURL: av})
	}
	for i, a := range doc.Actors {
		if i >= 15 || strings.TrimSpace(a.Name) == "" {
			break
		}
		role := "演员"
		if len(a.Roles) > 0 && strings.TrimSpace(a.Roles[0]) != "" {
			role = strings.TrimSpace(a.Roles[0])
		}
		av := a.Avatar.Normal
		if av == "" {
			av = a.Avatar.Large
		}
		cast = append(cast, CastMember{Name: a.Name, Character: role, ProfileURL: av})
	}

	dbID := subjectID
	return &RichSeriesDetails{
		Kind:          kind,
		Title:         strings.TrimSpace(doc.Title),
		OriginalTitle: strings.TrimSpace(doc.OriginalTitle),
		Year:          yr,
		Overview:      strings.TrimSpace(doc.Intro),
		Rating:        rat,
		RuntimeMin:    runtimeMin,
		DoubanID:      &dbID,
		ImdbID:        strings.ToLower(strings.TrimSpace(doc.Imdb)),
		PosterURL:     poster,
		BackdropURL:   poster,
		Genres:        strings.Join(doc.Genres, " · "),
		Cast:          cast,
		Source:        "douban",
	}
}

func (s *Scraper) fetchDoubanSubjectHTML(ctx context.Context, wantKind string, subjectID int) *RichSeriesDetails {
	u := fmt.Sprintf("%s/subject/%d/", s.doubanBase(), subjectID)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
	if err != nil {
		return nil
	}
	req.Header.Set("User-Agent", scraperBrowserUA)
	req.Header.Set("Referer", "https://movie.douban.com/")

	resp, err := s.Client.Do(req)
	if err != nil || resp.StatusCode != http.StatusOK {
		if resp != nil {
			resp.Body.Close()
		}
		return nil
	}
	defer resp.Body.Close()
	bodyBytes, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	body := string(bodyBytes)

	imdbID := ""
	if m := imdbInlineRx.FindStringSubmatch(body); len(m) == 2 {
		imdbID = strings.ToLower(m[1])
	}

	d := parseTitleJSONLD(body, wantKind, "douban", imdbID)
	if d != nil {
		d.DoubanID = &subjectID
	}
	return d
}

// IMDb uses either a single genre or a list, and ratings can be numeric
// or quoted. Skip unrelated schema blocks (breadcrumbs, recommendations).
type genreList []string

func (g *genreList) UnmarshalJSON(b []byte) error {
	var one string
	if json.Unmarshal(b, &one) == nil {
		*g = []string{one}
		return nil
	}
	return json.Unmarshal(b, (*[]string)(g))
}

func parseTitleJSONLD(body, wantKind, source, imdbID string) *RichSeriesDetails {
	for _, block := range jsonLDRx.FindAllStringSubmatch(body, 32) {
		if d := decodeTitleJSONLD(block[1], wantKind, source, imdbID); d != nil {
			return d
		}
	}
	return nil
}

func decodeTitleJSONLD(raw, wantKind, source, imdbID string) *RichSeriesDetails {
	var ld struct {
		URL           string   `json:"url"`
		Type          string   `json:"@type"`
		Name          string   `json:"name"`
		Image         string   `json:"image"`
		DatePublished string   `json:"datePublished"`
		Genre         genreList `json:"genre"`
		Description   string   `json:"description"`
		Actor         []struct {
			Name string `json:"name"`
		} `json:"actor"`
		AggregateRating struct {
			RatingValue json.Number `json:"ratingValue"`
		} `json:"aggregateRating"`
	}
	if err := json.Unmarshal([]byte(strings.ReplaceAll(raw, "\n", " "))), &ld); err != nil || strings.TrimSpace(ld.Name) == "" {
		return nil
	}

	switch strings.ToLower(ld.Type) {
	case "movie", "tvseries", "tvminiseries", "tvmovie", "creativework":
	default:
		return nil
	}
	if source == "imdb" && ld.URL != "" {
		u, err := url.Parse(ld.URL)
		if err != nil || strings.Trim(u.Path, "/") != "title/"+imdbID {
			return nil
		}
	}
	// Douban JSON-LD `name` often contains "中文名 Original English Name"
	title := strings.TrimSpace(html.UnescapeString(ld.Name))
	origTitle := ""
	if parts := strings.SplitN(title, " ", 2); len(parts) == 2 && hasHan(parts[0]) && !hasHan(parts[1]) {
		title = strings.TrimSpace(parts[0])
		origTitle = strings.TrimSpace(parts[1])
	}
	kind := wantKind
	if kind == "" {
		if strings.EqualFold(ld.Type, "TVSeries") {
			kind = "tv"
		} else {
			kind = "movie"
		}
	}
	var yr *int
	if len(ld.DatePublished) >= 4 {
		if y, err := strconv.Atoi(ld.DatePublished[:4]); err == nil && y > 1880 {
			yr = &y
		}
	}
	var rat *float64
	if rv, err := strconv.ParseFloat(ld.AggregateRating.RatingValue.String(), 64); err == nil && rv > 0 {
		rat = &rv
	}
	var cast []CastMember
	for i, a := range ld.Actor {
		if i >= 12 || strings.TrimSpace(a.Name) == "" {
			break
		}
		cast = append(cast, CastMember{Name: strings.TrimSpace(a.Name), Character: "演员"})
	}

	return &RichSeriesDetails{
		Kind:          kind,
		Title:         title,
		OriginalTitle: origTitle,
		Year:          yr,
		Overview:      strings.TrimSpace(html.UnescapeString(ld.Description)),
		Rating:        rat,
		ImdbID:        imdbID,
		PosterURL:     strings.TrimSpace(ld.Image),
		Genres:        strings.Join(ld.Genre, " · "),
		Cast:          cast,
		Source:        source,
	}
}

// FetchIMDbTitle never associates a different suggestion with an explicit tt ID.
// A suggestion is a poster/title fallback when the public page is unavailable.
func (s *Scraper) FetchIMDbTitle(ctx context.Context, kind, id string, hint *MatchCandidate) *RichSeriesDetails {
	id = strings.ToLower(strings.TrimSpace(id))
	if !imdbTitleID.MatchString(id) {
		return nil
	}
	base := "https://www.imdb.com"
	if s.imdbBase() != defaultImdbSuggestBase {
		base = s.imdbBase()
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, base+"/title/"+id+"/", nil)
	if err != nil {
		return nil
	}
	req.Header.Set("User-Agent", scraperBrowserUA)
	var d *RichSeriesDetails
	if resp, err := s.Client.Do(req); err == nil {
		if resp.StatusCode == http.StatusOK {
			raw, _ := io.ReadAll(io.LimitReader(resp.Body, 2<<20))
			d = parseTitleJSONLD(string(raw), kind, "imdb", id)
		}
		resp.Body.Close()
	}
	if d != nil && d.PosterURL != "" {
		return d
	}
	if hint == nil || hint.Title == "" || hint.ImdbID != id || hint.Source != "imdb" {
		hint = nil
		for _, c := range s.searchIMDbSuggest(ctx, kind, id) {
			if c.ImdbID == id {
				hint = &c
				break
			}
		}
	}
	if hint != nil {
		if d == nil && hint.Title != "" {
			d = &RichSeriesDetails{Kind: kind, ImdbID: id, Title: hint.Title,
				OriginalTitle: hint.OriginalTitle, Year: hint.Year, Source: "imdb"}
		}
		if d != nil {
			d.PosterURL = hint.PosterURL
		}
	}
	return d
}

// searchIMDbSuggest queries IMDb's completely free, zero-API-key suggestion CDN (`v3.sg.media-imdb.com`).
// Ideal for English / bilingual titles (`Star Wars`, `Superman`, `Downton Abbey`, `Shameless`).
func (s *Scraper) searchIMDbSuggest(ctx context.Context, wantKind, query string) []MatchCandidate {
	q := strings.TrimSpace(query)
	if q == "" {
		return nil
	}
	first := "x"
	for _, r := range strings.ToLower(q) {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') {
			first = string(r)
			break
		}
	}
	endpoint := fmt.Sprintf("%s/suggestion/%s/%s.json", s.imdbBase(), first, url.PathEscape(strings.ToLower(q)))
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return nil
	}
	req.Header.Set("User-Agent", scraperBrowserUA)
	req.Header.Set("Accept", "application/json")

	resp, err := s.Client.Do(req)
	if err != nil || resp.StatusCode != http.StatusOK {
		if resp != nil {
			resp.Body.Close()
		}
		return nil
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 512*1024))

	var doc struct {
		D []struct {
			ID  string `json:"id"`
			L   string `json:"l"`
			Q   string `json:"q"`
			QID string `json:"qid"`
			Y   int    `json:"y"`
			I   struct {
				ImageURL string `json:"imageUrl"`
			} `json:"i"`
		} `json:"d"`
	}
	if err := json.Unmarshal(raw, &doc); err != nil {
		return nil
	}

	var out []MatchCandidate
	for _, it := range doc.D {
		if !imdbTitleID.MatchString(it.ID) || strings.TrimSpace(it.L) == "" {
			continue // skip actor/name entries (`nm...`)
		}
		qid := strings.ToLower(strings.TrimSpace(it.QID))
		kind := "movie"
		if strings.Contains(qid, "tv") || strings.Contains(strings.ToLower(it.Q), "tv") {
			if wantKind == "anime" {
				kind = "anime"
			} else {
				kind = "tv"
			}
		}
		var yr *int
		if it.Y > 1880 {
			v := it.Y
			yr = &v
		}
		out = append(out, MatchCandidate{
			Source:        "imdb",
			ImdbID:        it.ID,
			Kind:          kind,
			Title:         strings.TrimSpace(it.L),
			OriginalTitle: strings.TrimSpace(it.L),
			Year:          yr,
			PosterURL:     strings.TrimSpace(it.I.ImageURL),
		})
		if len(out) >= 8 {
			break
		}
	}
	return out
}

// FindTMDBByIMDbID resolves an IMDb ID (`tt...`) to its exact TMDB entry via `/find/{id}?external_source=imdb_id`.
func (s *Scraper) FindTMDBByIMDbID(ctx context.Context, wantKind, imdbID string) *MatchCandidate {
	id := strings.ToLower(strings.TrimSpace(imdbID))
	if !strings.HasPrefix(id, "tt") || strings.TrimSpace(s.Cfg.TmdbAPIKey) == "" {
		return nil
	}
	u := fmt.Sprintf("%s/find/%s?external_source=imdb_id&language=zh-CN",
		strings.TrimRight(s.Cfg.TmdbAPIBase, "/"), url.PathEscape(id))
	req, err := BuildTMDBRequest(ctx, u, s.Cfg.TmdbAPIKey)
	if err != nil {
		return nil
	}
	resp, err := s.Client.Do(req)
	if err != nil || resp.StatusCode != http.StatusOK {
		if resp != nil {
			resp.Body.Close()
		}
		return nil
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 512*1024))

	type tmdbItem struct {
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
	var body struct {
		MovieResults []tmdbItem `json:"movie_results"`
		TVResults    []tmdbItem `json:"tv_results"`
	}
	if err := json.Unmarshal(raw, &body); err != nil {
		return nil
	}

	toCand := func(r tmdbItem, mediaKind string) *MatchCandidate {
		title, orig, date := r.Title, r.OrigTitle, r.ReleaseDate
		if mediaKind != "movie" {
			title, orig, date = r.Name, r.OrigName, r.FirstAirDate
		}
		var yr *int
		if len(date) >= 4 {
			if y, err := strconv.Atoi(date[:4]); err == nil && y > 1880 {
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
			Source:        "tmdb",
			ExternalID:    r.ID,
			ImdbID:        id,
			Kind:          mediaKind,
			Title:         title,
			OriginalTitle: orig,
			Year:          yr,
			Rating:        sc,
			Overview:      r.Overview,
			PosterURL:     poster,
			BackdropURL:   backdrop,
			Score:         1.0,
		}
	}

	if wantKind == "movie" {
		if len(body.MovieResults) > 0 {
			return toCand(body.MovieResults[0], "movie")
		}
		if len(body.TVResults) > 0 {
			return toCand(body.TVResults[0], "tv")
		}
	} else {
		if len(body.TVResults) > 0 {
			k := wantKind
			if k == "" {
				k = "tv"
			}
			return toCand(body.TVResults[0], k)
		}
		if len(body.MovieResults) > 0 {
			return toCand(body.MovieResults[0], "movie")
		}
	}
	return nil
}

// KeylessDetails resolves a ranked Douban/IMDb candidate without a TMDB
// dependency. Keep the selected subject's artwork if its detail page is down.
func (s *Scraper) KeylessDetails(ctx context.Context, kind string, c *MatchCandidate, alt string) *RichSeriesDetails {
	if c == nil || kind == "video_personal" {
		return nil
	}
	if c.Source == "imdb" {
		return s.FetchIMDbTitle(ctx, kind, c.ImdbID, c)
	}
	if c.Source != "douban" || c.ExternalID <= 0 {
		return nil
	}
	d, _ := s.FetchRichDoubanDetails(ctx, kind, c.ExternalID)
	if d == nil && c.Title != "" {
		d = &RichSeriesDetails{Kind: kind, Title: c.Title, OriginalTitle: c.OriginalTitle,
			Year: c.Year, DoubanID: &c.ExternalID, ImdbID: c.ImdbID, Source: "douban"}
	}
	if d == nil {
		return nil
	}
	if d.PosterURL == "" {
		d.PosterURL = c.PosterURL
	}
	if d.PosterURL != "" || ctx.Err() != nil {
		return d
	}
	// Only borrow art through a shared external ID or a strong same-year match.
	if d.ImdbID != "" {
		if other := s.FetchIMDbTitle(ctx, kind, d.ImdbID, nil); other != nil {
			d.PosterURL = other.PosterURL
		}
	} else if d.Year != nil {
		q := d.OriginalTitle
		if q == "" || hasHan(q) {
			q = alt
		}
		if q != "" && !hasHan(q) {
			best, score := PickBestCandidate(d.Title, q, kind, d.Year, s.searchIMDbSuggest(ctx, kind, q))
			if best != nil && best.Kind == kind && score >= 0.90 && best.Year != nil && *best.Year == *d.Year {
				d.PosterURL = best.PosterURL
			}
		}
	}
	return d
}
