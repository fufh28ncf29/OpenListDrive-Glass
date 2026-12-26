// Ported & adapted from user's NeoPlayer 1.7.3 (live.alist.mpv):
// - VideoCardUiConfig / MediaInfo badge extraction
// - WyzieSearchRepository (`https://sub.wyzie.io` online subtitle search & download)
// - DandanplayClient (`https://api.dandanplay.net` episode search, SHA-256 auth signature & danmaku parsing)
//
// Unified inside `engine-go` so Windows, macOS, iOS, and Android share ONE authoritative backend
// without duplicating network, parsing, or storage logic across 4 platforms.

package neoplayer

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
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
)

type MediaBadges struct {
	Resolution string   `json:"resolution,omitempty"` // 4K | 1080p | 720p
	Codec      string   `json:"codec,omitempty"`      // HEVC | AV1 | H.264 | VP9
	HDR        string   `json:"hdr,omitempty"`        // DV | HDR10+ | HDR10 | 10bit
	Audio      string   `json:"audio,omitempty"`      // Atmos | TrueHD | DTS-HD | DDP5.1 | FLAC
	Source     string   `json:"source,omitempty"`     // REMUX | BluRay | WEB-DL
	Pills      []string `json:"pills"`
}

type WyzieSubtitle struct {
	ID         string `json:"id"`
	URL        string `json:"url"`
	Format     string `json:"format"`
	Language   string `json:"language"`
	Display    string `json:"display"`
	Encoding   string `json:"encoding,omitempty"`
	IsHearing  bool   `json:"is_hearing_impaired,omitempty"`
	Source     string `json:"source,omitempty"`
	FileName   string `json:"file_name,omitempty"`
}

type DanmakuEpisode struct {
	AnimeID      int64  `json:"anime_id"`
	AnimeTitle   string `json:"anime_title"`
	EpisodeID    int64  `json:"episode_id"`
	EpisodeTitle string `json:"episode_title"`
	Type         string `json:"type,omitempty"`
}

type DanmakuComment struct {
	TimeSec float64 `json:"time_sec"`
	Mode    int     `json:"mode"`  // 1=scroll, 4=bottom, 5=top
	Color   int     `json:"color"` // 24-bit RGB integer
	Text    string  `json:"text"`
}

type SkipConfig struct {
	ScopeKey string `json:"scope_key"`
	IntroSec int    `json:"intro_sec"`
	OutroSec int    `json:"outro_sec"`
}

var (
	rx4K      = regexp.MustCompile(`(?i)\b(2160p|4k|uhd)\b`)
	rx1080    = regexp.MustCompile(`(?i)\b(1080[pi])\b`)
	rx720     = regexp.MustCompile(`(?i)\b(720p)\b`)
	rxHEVC    = regexp.MustCompile(`(?i)\b(hevc|x265|h\.?265)\b`)
	rxAV1     = regexp.MustCompile(`(?i)\b(av1)\b`)
	rxAVC     = regexp.MustCompile(`(?i)\b(x264|h\.?264|avc)\b`)
	rxVP9     = regexp.MustCompile(`(?i)\b(vp9)\b`)
	rxDV      = regexp.MustCompile(`(?i)\b(dv|dovi|dolby[ ._-]?vision)\b`)
	rxHDR10P  = regexp.MustCompile(`(?i)\b(hdr10\+|hdr10plus)\b`)
	rxHDR10   = regexp.MustCompile(`(?i)\b(hdr10|hdr)\b`)
	rx10Bit   = regexp.MustCompile(`(?i)\b(10bit|hi10p)\b`)
	rxAtmos   = regexp.MustCompile(`(?i)\b(atmos)\b`)
	rxTrueHD  = regexp.MustCompile(`(?i)\b(truehd)\b`)
	rxDTSHD   = regexp.MustCompile(`(?i)\b(dts-?hd|dts:x|dtsx)\b`)
	rxDDP     = regexp.MustCompile(`(?i)\b(ddp5\.?1|eac3|dd\+)\b`)
	rxFLAC    = regexp.MustCompile(`(?i)\b(flac)\b`)
	rxRemux   = regexp.MustCompile(`(?i)\b(remux)\b`)
	rxBluRay  = regexp.MustCompile(`(?i)\b(blu-?ray|bdrip)\b`)
	rxWebDL   = regexp.MustCompile(`(?i)\b(web-?dl|webrip)\b`)
)

// ExtractMediaBadges extracts NeoPlayer-style technical metadata pills from any video filename.
func ExtractMediaBadges(fileName string) MediaBadges {
	var b MediaBadges
	switch {
	case rx4K.MatchString(fileName):
		b.Resolution = "4K"
	case rx1080.MatchString(fileName):
		b.Resolution = "1080p"
	case rx720.MatchString(fileName):
		b.Resolution = "720p"
	}
	switch {
	case rxAV1.MatchString(fileName):
		b.Codec = "AV1"
	case rxHEVC.MatchString(fileName):
		b.Codec = "HEVC"
	case rxVP9.MatchString(fileName):
		b.Codec = "VP9"
	case rxAVC.MatchString(fileName):
		b.Codec = "H.264"
	}
	switch {
	case rxDV.MatchString(fileName):
		b.HDR = "Dolby Vision"
	case rxHDR10P.MatchString(fileName):
		b.HDR = "HDR10+"
	case rxHDR10.MatchString(fileName):
		b.HDR = "HDR10"
	case rx10Bit.MatchString(fileName):
		b.HDR = "10bit"
	}
	switch {
	case rxAtmos.MatchString(fileName):
		b.Audio = "Atmos"
	case rxTrueHD.MatchString(fileName):
		b.Audio = "TrueHD"
	case rxDTSHD.MatchString(fileName):
		b.Audio = "DTS-HD"
	case rxDDP.MatchString(fileName):
		b.Audio = "DDP5.1"
	case rxFLAC.MatchString(fileName):
		b.Audio = "FLAC"
	}
	switch {
	case rxRemux.MatchString(fileName):
		b.Source = "REMUX"
	case rxBluRay.MatchString(fileName):
		b.Source = "BluRay"
	case rxWebDL.MatchString(fileName):
		b.Source = "WEB-DL"
	}
	for _, v := range []string{b.Resolution, b.HDR, b.Codec, b.Audio, b.Source} {
		if v != "" {
			b.Pills = append(b.Pills, v)
		}
	}
	if b.Pills == nil {
		b.Pills = []string{}
	}
	return b
}

// SearchWyzieSubtitles queries Wyzie (`https://sub.wyzie.io`), adapted from NeoPlayer WyzieSearchRepository.java.
func SearchWyzieSubtitles(ctx context.Context, client *http.Client, tmdbID, query string, season, episode int, lang, apiKey string) ([]WyzieSubtitle, error) {
	if client == nil {
		client = &http.Client{Timeout: 15 * time.Second}
	}
	base := "https://sub.wyzie.io"
	id := strings.TrimSpace(tmdbID)
	if id == "" && strings.TrimSpace(query) != "" {
		// Step 1: resolve TMDB ID via Wyzie TMDB search endpoint
		qURL := base + "/api/tmdb/search?q=" + url.QueryEscape(strings.TrimSpace(query))
		if apiKey != "" {
			qURL += "&key=" + url.QueryEscape(apiKey)
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, qURL, nil)
		if err != nil {
			return nil, err
		}
		req.Header.Set("User-Agent", "OpenListDrive-Glass/1.0")
		resp, err := client.Do(req)
		if err == nil {
			defer resp.Body.Close()
			if resp.StatusCode == 200 {
				var sr struct {
					Results []struct {
						ID int `json:"id"`
					} `json:"results"`
				}
				if body, _ := io.ReadAll(io.LimitReader(resp.Body, 512*1024)); json.Unmarshal(body, &sr) == nil && len(sr.Results) > 0 {
					id = strconv.Itoa(sr.Results[0].ID)
				}
			}
		}
	}
	if id == "" {
		return []WyzieSubtitle{}, nil
	}

	params := url.Values{}
	params.Set("id", id)
	if season > 0 {
		params.Set("season", strconv.Itoa(season))
	}
	if episode > 0 {
		params.Set("episode", strconv.Itoa(episode))
	}
	if strings.TrimSpace(lang) != "" {
		params.Set("language", strings.TrimSpace(lang))
	}
	if strings.TrimSpace(apiKey) != "" {
		params.Set("key", strings.TrimSpace(apiKey))
	}
	searchURL := base + "/search?" + params.Encode()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, searchURL, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", "OpenListDrive-Glass/1.0")
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return nil, fmt.Errorf("wyzie subtitle search HTTP %d", resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, 2<<20))
	if err != nil {
		return nil, err
	}
	return ParseWyzieSubtitlePayload(body)
}

func ParseWyzieSubtitlePayload(raw []byte) ([]WyzieSubtitle, error) {
	var rows []struct {
		ID                string `json:"id"`
		URL               string `json:"url"`
		Format            string `json:"format"`
		Language          string `json:"language"`
		Display           string `json:"display"`
		Encoding          string `json:"encoding"`
		IsHearingImpaired bool   `json:"isHearingImpaired"`
		Source            string `json:"source"`
		Media             string `json:"media"`
	}
	if err := json.Unmarshal(raw, &rows); err != nil {
		return nil, err
	}
	out := make([]WyzieSubtitle, 0, len(rows))
	for _, r := range rows {
		if strings.TrimSpace(r.URL) == "" {
			continue
		}
		fmtExt := strings.ToLower(strings.TrimPrefix(strings.TrimSpace(r.Format), "."))
		if fmtExt == "" {
			fmtExt = "srt"
		}
		out = append(out, WyzieSubtitle{
			ID:        r.ID,
			URL:       r.URL,
			Format:    fmtExt,
			Language:  r.Language,
			Display:   r.Display,
			Encoding:  r.Encoding,
			IsHearing: r.IsHearingImpaired,
			Source:    r.Source,
			FileName:  r.Media,
		})
	}
	return out, nil
}

// GenerateDandanSignature mirrors NeoPlayer DandanplayClient.generateSignature (Base64(SHA-256(appId + ts + path + secret))).
func GenerateDandanSignature(appID string, timestamp int64, apiPath, appSecret string) string {
	raw := fmt.Sprintf("%s%d%s%s", appID, timestamp, apiPath, appSecret)
	sum := sha256.Sum256([]byte(raw))
	return base64.StdEncoding.EncodeToString(sum[:])
}

func SearchDandanEpisodes(ctx context.Context, client *http.Client, baseURL, appID, appSecret, anime, episode string) ([]DanmakuEpisode, error) {
	if client == nil {
		client = &http.Client{Timeout: 15 * time.Second}
	}
	if strings.TrimSpace(baseURL) == "" {
		baseURL = "https://api.dandanplay.net"
	}
	baseURL = strings.TrimRight(baseURL, "/")
	apiPath := "/api/v2/search/episodes"
	q := url.Values{}
	q.Set("anime", strings.TrimSpace(anime))
	if strings.TrimSpace(episode) != "" {
		q.Set("episode", strings.TrimSpace(episode))
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, baseURL+apiPath+"?"+q.Encode(), nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", "OpenListDrive-Glass/1.0")
	if appID != "" && appSecret != "" {
		ts := time.Now().Unix()
		req.Header.Set("X-AppId", appID)
		req.Header.Set("X-Timestamp", strconv.FormatInt(ts, 10))
		req.Header.Set("X-Signature", GenerateDandanSignature(appID, ts, apiPath, appSecret))
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return nil, fmt.Errorf("dandanplay search HTTP %d", resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, 2<<20))
	if err != nil {
		return nil, err
	}
	var sr struct {
		Animes []struct {
			AnimeID    int64  `json:"animeId"`
			AnimeTitle string `json:"animeTitle"`
			Type       string `json:"typeDescription"`
			Episodes   []struct {
				EpisodeID    int64  `json:"episodeId"`
				EpisodeTitle string `json:"episodeTitle"`
			} `json:"episodes"`
		} `json:"animes"`
	}
	if err := json.Unmarshal(body, &sr); err != nil {
		return nil, err
	}
	var out []DanmakuEpisode
	for _, a := range sr.Animes {
		for _, ep := range a.Episodes {
			out = append(out, DanmakuEpisode{
				AnimeID:      a.AnimeID,
				AnimeTitle:   a.AnimeTitle,
				EpisodeID:    ep.EpisodeID,
				EpisodeTitle: ep.EpisodeTitle,
				Type:         a.Type,
			})
		}
	}
	if out == nil {
		out = []DanmakuEpisode{}
	}
	return out, nil
}

func FetchDandanComments(ctx context.Context, client *http.Client, baseURL, appID, appSecret string, episodeID int64) ([]DanmakuComment, error) {
	if client == nil {
		client = &http.Client{Timeout: 20 * time.Second}
	}
	if strings.TrimSpace(baseURL) == "" {
		baseURL = "https://api.dandanplay.net"
	}
	baseURL = strings.TrimRight(baseURL, "/")
	apiPath := fmt.Sprintf("/api/v2/comment/%d", episodeID)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, baseURL+apiPath+"?withRelated=true", nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", "OpenListDrive-Glass/1.0")
	if appID != "" && appSecret != "" {
		ts := time.Now().Unix()
		req.Header.Set("X-AppId", appID)
		req.Header.Set("X-Timestamp", strconv.FormatInt(ts, 10))
		req.Header.Set("X-Signature", GenerateDandanSignature(appID, ts, apiPath, appSecret))
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return nil, fmt.Errorf("dandanplay comments HTTP %d", resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, 6<<20))
	if err != nil {
		return nil, err
	}
	return ParseDandanCommentsPayload(body)
}

func ParseDandanCommentsPayload(raw []byte) ([]DanmakuComment, error) {
	var resp struct {
		Comments []struct {
			P string `json:"p"` // "timeSec,mode,colorInt,uid"
			M string `json:"m"`
		} `json:"comments"`
	}
	if err := json.Unmarshal(raw, &resp); err != nil {
		return nil, err
	}
	out := make([]DanmakuComment, 0, len(resp.Comments))
	for _, c := range resp.Comments {
		txt := strings.TrimSpace(c.M)
		if txt == "" {
			continue
		}
		parts := strings.Split(c.P, ",")
		if len(parts) < 3 {
			continue
		}
		sec, err := strconv.ParseFloat(strings.TrimSpace(parts[0]), 64)
		if err != nil {
			continue
		}
		mode, _ := strconv.Atoi(strings.TrimSpace(parts[1]))
		if mode == 0 {
			mode = 1
		}
		col, _ := strconv.Atoi(strings.TrimSpace(parts[2]))
		if col == 0 {
			col = 0xFFFFFF
		}
		out = append(out, DanmakuComment{TimeSec: sec, Mode: mode, Color: col, Text: txt})
	}
	sort.Slice(out, func(i, j int) bool { return out[i].TimeSec < out[j].TimeSec })
	return out, nil
}

// BuildSidecarSubtitlePath creates a standard Emby/Jellyfin/mpv sibling subtitle path next to the video.
func BuildSidecarSubtitlePath(videoRemotePath, lang, format string) string {
	dir := path.Dir(videoRemotePath)
	base := path.Base(videoRemotePath)
	stem := strings.TrimSuffix(base, path.Ext(base))
	cleanLang := strings.ToLower(strings.TrimSpace(lang))
	if cleanLang == "" {
		cleanLang = "zh"
	}
	cleanExt := strings.ToLower(strings.TrimPrefix(strings.TrimSpace(format), "."))
	if cleanExt == "" {
		cleanExt = "srt"
	}
	return path.Join(dir, fmt.Sprintf("%s.%s.%s", stem, cleanLang, cleanExt))
}
