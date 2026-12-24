package lyrics

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"time"
)

// Multi-source synced lyrics aggregator inspired by BetterLyrics (GPL-3.0) & SPlayer (AGPL-3.0).
// Priority: 1) Sibling .lrc  2) LRCLIB (free, synced)  3) NetEase Cloud Music (Chinese/Japanese/K-Pop synced + translation).

type Line struct {
	TimeMs      int64  `json:"time_ms"`
	Text        string `json:"text"`
	Translation string `json:"translation,omitempty"`
}

type Result struct {
	Source string `json:"source"` // sibling_lrc | lrclib | netease | none
	Lines  []Line `json:"lines"`
}

type Aggregator struct {
	Client *http.Client
}

func NewAggregator() *Aggregator {
	return &Aggregator{Client: &http.Client{Timeout: 10 * time.Second}}
}

var (
	tsRegex       = regexp.MustCompile(`\[(\d{1,2}):(\d{2})(?:[.:](\d{1,3}))?\]`)
	leadingNumRx  = regexp.MustCompile(`^\s*\d{1,3}[\s._-]+`)
	bracketTagRx  = regexp.MustCompile(`\[[^\]]*\]|\([^)]*\)`)
)

func GuessArtistAndTitle(fileName string) (artist, title string) {
	stem := fileName
	if dot := strings.LastIndex(stem, "."); dot > 0 {
		stem = stem[:dot]
	}
	stem = leadingNumRx.ReplaceAllString(stem, "")
	stem = strings.TrimSpace(stem)
	if parts := strings.SplitN(stem, " - ", 2); len(parts) == 2 {
		return strings.TrimSpace(parts[0]), strings.TrimSpace(parts[1])
	}
	return "", strings.TrimSpace(bracketTagRx.ReplaceAllString(stem, ""))
}

func ParseLRC(raw, rawTranslation string) []Line {
	mainLines := parseSingleLRC(raw)
	if strings.TrimSpace(rawTranslation) != "" {
		transMap := map[int64]string{}
		for _, tl := range parseSingleLRC(rawTranslation) {
			transMap[tl.TimeMs] = tl.Text
		}
		for i := range mainLines {
			if tr, ok := transMap[mainLines[i].TimeMs]; ok && tr != mainLines[i].Text {
				mainLines[i].Translation = tr
			}
		}
	}
	return mainLines
}

func parseSingleLRC(raw string) []Line {
	var out []Line
	for _, row := range strings.Split(strings.ReplaceAll(raw, "\r\n", "\n"), "\n") {
		matches := tsRegex.FindAllStringSubmatchIndex(row, -1)
		if len(matches) == 0 {
			continue
		}
		lastEnd := matches[len(matches)-1][1]
		text := strings.TrimSpace(row[lastEnd:])
		if text == "" {
			continue
		}
		for _, m := range matches {
			min, _ := strconv.ParseInt(row[m[2]:m[3]], 10, 64)
			sec, _ := strconv.ParseInt(row[m[4]:m[5]], 10, 64)
			var ms int64
			if m[6] >= 0 && m[7] > m[6] {
				frac := row[m[6]:m[7]]
				if len(frac) == 1 {
					frac += "00"
				} else if len(frac) == 2 {
					frac += "0"
				}
				ms, _ = strconv.ParseInt(frac[:3], 10, 64)
			}
			out = append(out, Line{TimeMs: (min*60+sec)*1000 + ms, Text: text})
		}
	}
	// Simple insertion sort by TimeMs (already nearly sorted)
	for i := 1; i < len(out); i++ {
		cur := out[i]
		j := i - 1
		for j >= 0 && out[j].TimeMs > cur.TimeMs {
			out[j+1] = out[j]
			j--
		}
		out[j+1] = cur
	}
	return out
}

func (a *Aggregator) FetchOnline(ctx context.Context, artist, title string, enableChineseSources bool) Result {
	q := strings.TrimSpace(artist + " " + title)
	if q == "" {
		return Result{Source: "none"}
	}
	if lines := a.fetchLRCLIB(ctx, q); len(lines) > 0 {
		return Result{Source: "lrclib", Lines: lines}
	}
	if enableChineseSources {
		if lines := a.fetchNetEase(ctx, q); len(lines) > 0 {
			return Result{Source: "netease", Lines: lines}
		}
		if lines := a.fetchQQMusic(ctx, q); len(lines) > 0 {
			return Result{Source: "qqmusic", Lines: lines}
		}
	}
	return Result{Source: "none"}
}

func (a *Aggregator) fetchLRCLIB(ctx context.Context, query string) []Line {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet,
		"https://lrclib.net/api/search?q="+url.QueryEscape(query), nil)
	if err != nil {
		return nil
	}
	req.Header.Set("User-Agent", "OpenListDrive-Glass/1.0")
	resp, err := a.Client.Do(req)
	if err != nil || resp.StatusCode != 200 {
		return nil
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 512*1024))
	var hits []struct {
		SyncedLyrics string `json:"syncedLyrics"`
	}
	if err := json.Unmarshal(body, &hits); err != nil {
		return nil
	}
	for _, h := range hits {
		if strings.TrimSpace(h.SyncedLyrics) != "" {
			if lines := ParseLRC(h.SyncedLyrics, ""); len(lines) > 0 {
				return lines
			}
		}
	}
	return nil
}

func (a *Aggregator) fetchNetEase(ctx context.Context, query string) []Line {
	searchURL := "https://music.163.com/api/search/get?type=1&limit=3&s=" + url.QueryEscape(query)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, searchURL, nil)
	if err != nil {
		return nil
	}
	req.Header.Set("User-Agent", "Mozilla/5.0")
	req.Header.Set("Referer", "https://music.163.com/")
	resp, err := a.Client.Do(req)
	if err != nil || resp.StatusCode != 200 {
		return nil
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 256*1024))
	var sr struct {
		Result struct {
			Songs []struct {
				ID int64 `json:"id"`
			} `json:"songs"`
		} `json:"result"`
	}
	if err := json.Unmarshal(body, &sr); err != nil || len(sr.Result.Songs) == 0 {
		return nil
	}
	songID := sr.Result.Songs[0].ID
	lrcURL := fmt.Sprintf("https://music.163.com/api/song/lyric?id=%d&lv=1&tv=1", songID)
	lreq, err := http.NewRequestWithContext(ctx, http.MethodGet, lrcURL, nil)
	if err != nil {
		return nil
	}
	lreq.Header.Set("User-Agent", "Mozilla/5.0")
	lreq.Header.Set("Referer", "https://music.163.com/")
	lresp, err := a.Client.Do(lreq)
	if err != nil || lresp.StatusCode != 200 {
		return nil
	}
	defer lresp.Body.Close()
	lbody, _ := io.ReadAll(io.LimitReader(lresp.Body, 512*1024))
	var lr struct {
		Lrc struct {
			Lyric string `json:"lyric"`
		} `json:"lrc"`
		Tlyric struct {
			Lyric string `json:"lyric"`
		} `json:"tlyric"`
	}
	if err := json.Unmarshal(lbody, &lr); err != nil {
		return nil
	}
	return ParseLRC(lr.Lrc.Lyric, lr.Tlyric.Lyric)
}

func (a *Aggregator) fetchQQMusic(ctx context.Context, query string) []Line {
	searchURL := "https://c.y.qq.com/soso/fcgi-bin/client_search_cp?w=" + url.QueryEscape(query) + "&p=1&n=3&format=json"
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, searchURL, nil)
	if err != nil {
		return nil
	}
	req.Header.Set("User-Agent", "Mozilla/5.0")
	req.Header.Set("Referer", "https://y.qq.com/")
	resp, err := a.Client.Do(req)
	if err != nil || resp.StatusCode != 200 {
		return nil
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 256*1024))
	var sr struct {
		Data struct {
			Song struct {
				List []struct {
					SongMid string `json:"songmid"`
				} `json:"list"`
			} `json:"song"`
		} `json:"data"`
	}
	if err := json.Unmarshal(body, &sr); err != nil || len(sr.Data.Song.List) == 0 {
		return nil
	}
	mid := sr.Data.Song.List[0].SongMid
	if mid == "" {
		return nil
	}
	lrcURL := "https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg?songmid=" + url.QueryEscape(mid) + "&format=json&nobase64=1"
	lreq, err := http.NewRequestWithContext(ctx, http.MethodGet, lrcURL, nil)
	if err != nil {
		return nil
	}
	lreq.Header.Set("User-Agent", "Mozilla/5.0")
	lreq.Header.Set("Referer", "https://y.qq.com/")
	lresp, err := a.Client.Do(lreq)
	if err != nil || lresp.StatusCode != 200 {
		return nil
	}
	defer lresp.Body.Close()
	lbody, _ := io.ReadAll(io.LimitReader(lresp.Body, 512*1024))
	var lr struct {
		Lyric string `json:"lyric"`
		Trans string `json:"trans"`
	}
	if err := json.Unmarshal(lbody, &lr); err != nil {
		return nil
	}
	return ParseLRC(lr.Lyric, lr.Trans)
}
