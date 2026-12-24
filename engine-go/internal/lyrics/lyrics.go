package lyrics

import (
	"context"
	"encoding/json"
	"encoding/xml"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
)

// Multi-source synced & verbatim karaoke lyrics engine adapted from BetterLyrics (GPL-3.0) & SPlayer (AGPL-3.0).
// Supports:
//  1) Enhanced LRC with word-by-word `<mm:ss.xx>` / `[mm:ss.xx]` syllable timing (BetterLyrics LyricsContentParser.Lrc.cs)
//  2) NetEase Cloud Music YRC verbatim syllable lyrics `[start,dur](offset,dur,0)字` + `tlyric` bilingual translation
//  3) Apple Music / AMLL TTML `<p begin="..." end="..."><span begin="..." end="...">word</span></p>`
//  4) LRCLIB free synced lyrics + QQ Music fallback

type Syllable struct {
	StartMs int64  `json:"start_ms"`
	EndMs   int64  `json:"end_ms"`
	Text    string `json:"text"`
}

type Line struct {
	TimeMs      int64      `json:"time_ms"`
	EndTimeMs   int64      `json:"end_time_ms,omitempty"`
	Text        string     `json:"text"`
	Translation string     `json:"translation,omitempty"`
	Syllables   []Syllable `json:"syllables,omitempty"`
}

type Result struct {
	Source     string `json:"source"` // sibling_lrc | lrclib | netease_yrc | netease | qqmusic | none
	HasKaraoke bool   `json:"has_karaoke,omitempty"`
	Lines      []Line `json:"lines"`
}

type Aggregator struct {
	Client *http.Client
}

func NewAggregator() *Aggregator {
	return &Aggregator{Client: &http.Client{Timeout: 10 * time.Second}}
}

var (
	tsRegex       = regexp.MustCompile(`\[(\d{1,2}):(\d{2})(?:[.:](\d{1,3}))?\]`)
	syllableRx    = regexp.MustCompile(`(?:\[|<)(\d{1,2}):(\d{2})[.:](\d{1,3})(?:\]|>)([^\[\]<>]*)`)
	yrcLineRx     = regexp.MustCompile(`^\[(\d+),(\d+)\](.*)$`)
	yrcWordRx     = regexp.MustCompile(`\((\d+),(\d+),\d+\)([^(]*)`)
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

func parseFracMs(frac string) int64 {
	if frac == "" {
		return 0
	}
	if len(frac) == 1 {
		frac += "00"
	} else if len(frac) == 2 {
		frac += "0"
	}
	ms, _ := strconv.ParseInt(frac[:3], 10, 64)
	return ms
}

// ParseAny auto-detects TTML, NetEase YRC, or Enhanced/Standard LRC.
func ParseAny(raw, rawTranslation string) []Line {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return nil
	}
	if strings.Contains(trimmed, "<tt") || strings.Contains(trimmed, "<p begin=") {
		if lines := ParseTTML(trimmed); len(lines) > 0 {
			return mergeTranslations(lines, rawTranslation)
		}
	}
	if strings.Contains(trimmed, "](") && yrcWordRx.MatchString(trimmed) {
		if lines := ParseYRC(trimmed, rawTranslation); len(lines) > 0 {
			return lines
		}
	}
	return ParseLRC(trimmed, rawTranslation)
}

func ParseLRC(raw, rawTranslation string) []Line {
	mainLines := parseSingleLRC(raw)
	return mergeTranslations(mainLines, rawTranslation)
}

func mergeTranslations(mainLines []Line, rawTranslation string) []Line {
	if len(mainLines) == 0 || strings.TrimSpace(rawTranslation) == "" {
		return mainLines
	}
	transLines := parseSingleLRC(rawTranslation)
	if len(transLines) == 0 {
		return mainLines
	}
	for i := range mainLines {
		bestIdx := -1
		var bestDiff int64 = 450 // tolerate <=450ms drift between YRC and tlyric timestamps
		for j, tl := range transLines {
			diff := tl.TimeMs - mainLines[i].TimeMs
			if diff < 0 {
				diff = -diff
			}
			if diff <= bestDiff {
				bestDiff = diff
				bestIdx = j
			}
		}
		if bestIdx >= 0 && transLines[bestIdx].Text != mainLines[i].Text {
			mainLines[i].Translation = transLines[bestIdx].Text
		}
	}
	return mainLines
}

func parseSingleLRC(raw string) []Line {
	var out []Line
	for _, row := range strings.Split(strings.ReplaceAll(raw, "\r\n", "\n"), "\n") {
		row = strings.TrimSpace(row)
		if row == "" {
			continue
		}
		// BetterLyrics LyricsContentParser.Lrc.cs: detect Enhanced LRC `<mm:ss.xx>word` syllable timing
		if strings.Contains(row, "<") {
			sMatches := syllableRx.FindAllStringSubmatch(row, -1)
			if len(sMatches) > 1 {
				var syls []Syllable
				var sb strings.Builder
				for _, m := range sMatches {
					min, _ := strconv.ParseInt(m[1], 10, 64)
					sec, _ := strconv.ParseInt(m[2], 10, 64)
					tMs := (min*60+sec)*1000 + parseFracMs(m[3])
					txt := m[4]
					if txt == "" {
						continue
					}
					syls = append(syls, Syllable{StartMs: tMs, Text: txt})
					sb.WriteString(txt)
				}
				if len(syls) > 0 {
					for i := 0; i < len(syls)-1; i++ {
						syls[i].EndMs = syls[i+1].StartMs
					}
					syls[len(syls)-1].EndMs = syls[len(syls)-1].StartMs + 450
					text := strings.TrimSpace(sb.String())
					if text != "" && text != "//" {
						out = append(out, Line{
							TimeMs:    syls[0].StartMs,
							EndTimeMs: syls[len(syls)-1].EndMs,
							Text:      text,
							Syllables: syls,
						})
					}
					continue
				}
			}
		}

		matches := tsRegex.FindAllStringSubmatchIndex(row, -1)
		if len(matches) == 0 {
			continue
		}
		lastEnd := matches[len(matches)-1][1]
		text := strings.TrimSpace(row[lastEnd:])
		if text == "" || text == "//" {
			continue
		}
		for _, m := range matches {
			min, _ := strconv.ParseInt(row[m[2]:m[3]], 10, 64)
			sec, _ := strconv.ParseInt(row[m[4]:m[5]], 10, 64)
			var ms int64
			if m[6] >= 0 && m[7] > m[6] {
				ms = parseFracMs(row[m[6]:m[7]])
			}
			out = append(out, Line{TimeMs: (min*60+sec)*1000 + ms, Text: text})
		}
	}
	sort.SliceStable(out, func(i, j int) bool { return out[i].TimeMs < out[j].TimeMs })
	// Merge same-timestamp bilingual LRC lines (e.g., original + translation stacked in one .lrc file)
	var merged []Line
	for _, cur := range out {
		if len(merged) > 0 && merged[len(merged)-1].TimeMs == cur.TimeMs && merged[len(merged)-1].Translation == "" && merged[len(merged)-1].Text != cur.Text {
			merged[len(merged)-1].Translation = cur.Text
		} else {
			merged = append(merged, cur)
		}
	}
	return merged
}

// ParseYRC parses NetEase Cloud Music verbatim syllable lyrics: `[startMs,durMs](sylStart,sylDur,0)text...`
func ParseYRC(raw, rawTranslation string) []Line {
	var out []Line
	for _, row := range strings.Split(strings.ReplaceAll(raw, "\r\n", "\n"), "\n") {
		row = strings.TrimSpace(row)
		m := yrcLineRx.FindStringSubmatch(row)
		if len(m) != 4 {
			continue
		}
		lineStart, _ := strconv.ParseInt(m[1], 10, 64)
		lineDur, _ := strconv.ParseInt(m[2], 10, 64)
		body := m[3]
		wMatches := yrcWordRx.FindAllStringSubmatch(body, -1)
		if len(wMatches) == 0 {
			continue
		}
		var syls []Syllable
		var sb strings.Builder
		for _, wm := range wMatches {
			st, _ := strconv.ParseInt(wm[1], 10, 64)
			du, _ := strconv.ParseInt(wm[2], 10, 64)
			txt := wm[3]
			if txt == "" {
				continue
			}
			syls = append(syls, Syllable{StartMs: st, EndMs: st + du, Text: txt})
			sb.WriteString(txt)
		}
		fullText := strings.TrimSpace(sb.String())
		if fullText == "" {
			continue
		}
		out = append(out, Line{
			TimeMs:    lineStart,
			EndTimeMs: lineStart + lineDur,
			Text:      fullText,
			Syllables: syls,
		})
	}
	sort.SliceStable(out, func(i, j int) bool { return out[i].TimeMs < out[j].TimeMs })
	return mergeTranslations(out, rawTranslation)
}

func parseTTMLTime(raw string) (int64, bool) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return 0, false
	}
	if strings.HasSuffix(s, "ms") {
		f, err := strconv.ParseFloat(strings.TrimSuffix(s, "ms"), 64)
		return int64(f), err == nil
	}
	if strings.HasSuffix(s, "s") && !strings.Contains(s, ":") {
		f, err := strconv.ParseFloat(strings.TrimSuffix(s, "s"), 64)
		return int64(f * 1000), err == nil
	}
	parts := strings.Split(s, ":")
	switch len(parts) {
	case 2:
		m, err1 := strconv.ParseInt(parts[0], 10, 64)
		sec, err2 := strconv.ParseFloat(parts[1], 64)
		return m*60000 + int64(sec*1000), err1 == nil && err2 == nil
	case 3:
		h, err0 := strconv.ParseInt(parts[0], 10, 64)
		m, err1 := strconv.ParseInt(parts[1], 10, 64)
		sec, err2 := strconv.ParseFloat(parts[2], 64)
		return h*3600000 + m*60000 + int64(sec*1000), err0 == nil && err1 == nil && err2 == nil
	default:
		f, err := strconv.ParseFloat(s, 64)
		return int64(f * 1000), err == nil
	}
}

// ParseTTML parses Apple Music / BetterLyrics AMLL TTML word-synced lyrics.
func ParseTTML(raw string) []Line {
	dec := xml.NewDecoder(strings.NewReader(raw))
	var out []Line
	inP := false
	var curLine Line
	var lineBuf strings.Builder
	inSpan := false
	spanRole := ""
	var curSyl Syllable
	var spanBuf strings.Builder

	for {
		tok, err := dec.Token()
		if err != nil {
			break
		}
		switch t := tok.(type) {
		case xml.StartElement:
			name := strings.ToLower(t.Name.Local)
			if name == "p" {
				inP = true
				curLine = Line{}
				lineBuf.Reset()
				for _, a := range t.Attr {
					switch strings.ToLower(a.Name.Local) {
					case "begin":
						if ms, ok := parseTTMLTime(a.Value); ok {
							curLine.TimeMs = ms
						}
					case "end":
						if ms, ok := parseTTMLTime(a.Value); ok {
							curLine.EndTimeMs = ms
						}
					}
				}
			} else if name == "span" && inP {
				inSpan = true
				spanRole = ""
				curSyl = Syllable{}
				spanBuf.Reset()
				for _, a := range t.Attr {
					ln := strings.ToLower(a.Name.Local)
					switch ln {
					case "role":
						spanRole = strings.ToLower(a.Value)
					case "begin":
						if ms, ok := parseTTMLTime(a.Value); ok {
							curSyl.StartMs = ms
						}
					case "end":
						if ms, ok := parseTTMLTime(a.Value); ok {
							curSyl.EndMs = ms
						}
					}
				}
			}
		case xml.CharData:
			if inSpan {
				spanBuf.WriteString(string(t))
			} else if inP {
				lineBuf.WriteString(string(t))
			}
		case xml.EndElement:
			name := strings.ToLower(t.Name.Local)
			if name == "span" && inSpan {
				txt := spanBuf.String()
				if spanRole == "x-translation" {
					curLine.Translation = strings.TrimSpace(txt)
				} else if spanRole != "x-roman" && txt != "" {
					if curSyl.EndMs > curSyl.StartMs || curSyl.StartMs > 0 {
						curSyl.Text = txt
						curLine.Syllables = append(curLine.Syllables, curSyl)
					}
					lineBuf.WriteString(txt)
				}
				inSpan = false
			} else if name == "p" && inP {
				text := strings.TrimSpace(lineBuf.String())
				if text != "" {
					curLine.Text = text
					if curLine.TimeMs == 0 && len(curLine.Syllables) > 0 {
						curLine.TimeMs = curLine.Syllables[0].StartMs
					}
					out = append(out, curLine)
				}
				inP = false
			}
		}
	}
	sort.SliceStable(out, func(i, j int) bool { return out[i].TimeMs < out[j].TimeMs })
	return out
}

func hasKaraoke(lines []Line) bool {
	for _, l := range lines {
		if len(l.Syllables) > 1 {
			return true
		}
	}
	return false
}

func (a *Aggregator) FetchOnline(ctx context.Context, artist, title string, enableChineseSources bool) Result {
	q := strings.TrimSpace(artist + " " + title)
	if q == "" {
		return Result{Source: "none"}
	}
	// Prefer NetEase YRC verbatim karaoke + bilingual translation when Chinese sources are enabled
	if enableChineseSources {
		if lines, isYrc := a.fetchNetEase(ctx, q); len(lines) > 0 {
			src := "netease"
			if isYrc {
				src = "netease_yrc"
			}
			return Result{Source: src, HasKaraoke: isYrc || hasKaraoke(lines), Lines: lines}
		}
	}
	if lines := a.fetchLRCLIB(ctx, q); len(lines) > 0 {
		return Result{Source: "lrclib", HasKaraoke: hasKaraoke(lines), Lines: lines}
	}
	if enableChineseSources {
		if lines := a.fetchQQMusic(ctx, q); len(lines) > 0 {
			return Result{Source: "qqmusic", HasKaraoke: hasKaraoke(lines), Lines: lines}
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
			if lines := ParseAny(h.SyncedLyrics, ""); len(lines) > 0 {
				return lines
			}
		}
	}
	return nil
}

func (a *Aggregator) fetchNetEase(ctx context.Context, query string) ([]Line, bool) {
	searchURL := "https://music.163.com/api/search/get?type=1&limit=3&s=" + url.QueryEscape(query)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, searchURL, nil)
	if err != nil {
		return nil, false
	}
	req.Header.Set("User-Agent", "Mozilla/5.0")
	req.Header.Set("Referer", "https://music.163.com/")
	resp, err := a.Client.Do(req)
	if err != nil || resp.StatusCode != 200 {
		return nil, false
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
		return nil, false
	}
	songID := sr.Result.Songs[0].ID
	// Request yv=1 (verbatim YRC karaoke) alongside lv=1 & tv=1 (bilingual translation)!
	lrcURL := fmt.Sprintf("https://music.163.com/api/song/lyric?id=%d&lv=1&tv=1&yv=1", songID)
	lreq, err := http.NewRequestWithContext(ctx, http.MethodGet, lrcURL, nil)
	if err != nil {
		return nil, false
	}
	lreq.Header.Set("User-Agent", "Mozilla/5.0")
	lreq.Header.Set("Referer", "https://music.163.com/")
	lresp, err := a.Client.Do(lreq)
	if err != nil || lresp.StatusCode != 200 {
		return nil, false
	}
	defer lresp.Body.Close()
	lbody, _ := io.ReadAll(io.LimitReader(lresp.Body, 768*1024))
	var lr struct {
		Lrc    struct{ Lyric string `json:"lyric"` } `json:"lrc"`
		Tlyric struct{ Lyric string `json:"lyric"` } `json:"tlyric"`
		Yrc    struct{ Lyric string `json:"lyric"` } `json:"yrc"`
		Ytlrc  struct{ Lyric string `json:"lyric"` } `json:"ytlrc"`
	}
	if err := json.Unmarshal(lbody, &lr); err != nil {
		return nil, false
	}
	tr := lr.Ytlrc.Lyric
	if strings.TrimSpace(tr) == "" {
		tr = lr.Tlyric.Lyric
	}
	if strings.TrimSpace(lr.Yrc.Lyric) != "" {
		if yrcLines := ParseYRC(lr.Yrc.Lyric, tr); len(yrcLines) > 0 {
			return yrcLines, true
		}
	}
	return ParseLRC(lr.Lrc.Lyric, tr), false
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
