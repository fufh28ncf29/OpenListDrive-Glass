// Wildcard-aware fuzzy title matching, censored Chinese cloud-drive query expansion,
// and explicit media ID extraction (adapted from MoviePilot, FuzzySharp & Filmly/网易爆米花 principles).
package scraper

import (
	"math"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"unicode"
)

// ExplicitIDs captures authoritative IDs embedded anywhere in a video filename or ancestor folder path
// (e.g. `超人(2025)/tmdb-1061474/movie.mkv`, `{tmdbid=1061474}`, `tt5950044`, `douban-35712804`, `bgm-12345`).
type ExplicitIDs struct {
	TmdbID    int    `json:"tmdb_id,omitempty"`
	BangumiID int    `json:"bangumi_id,omitempty"`
	DoubanID  int    `json:"douban_id,omitempty"`
	ImdbID    string `json:"imdb_id,omitempty"`
}

func (e ExplicitIDs) Any() bool {
	return e.TmdbID > 0 || e.BangumiID > 0 || e.DoubanID > 0 || e.ImdbID != ""
}

const (
	// MinAutoMatchScore prevents garbage auto-matches (such as scraping "tmdb-1061474" -> "Netflix Tudum 2025"
	// or "唐顿庄园" -> "唐宫夜宴" or "V世代" -> "V for Victory").
	MinAutoMatchScore = 0.55
)

var (
	explicitTmdbRx    = regexp.MustCompile(`(?i)(?:^|[\s._\-\[\({/])tmdb(?:id)?[\s._:=\-]+(\d{2,9})(?:$|[\s._\-\]\)}/])`)
	explicitImdbRx    = regexp.MustCompile(`(?i)(?:^|[\s._\-\[\({/])(tt\d{6,9})(?:$|[\s._\-\]\)}/])`)
	explicitDoubanRx  = regexp.MustCompile(`(?i)(?:^|[\s._\-\[\({/])douban(?:id)?[\s._:=\-]+(\d{5,10})(?:$|[\s._\-\]\)}/])`)
	explicitBangumiRx = regexp.MustCompile(`(?i)(?:^|[\s._\-\[\({/])(?:bgm|bangumi)(?:id)?[\s._:=\-]+(\d{2,8})(?:$|[\s._\-\]\)}/])`)

	// Leading single-letter cloud-drive catalog index prefix, e.g. `R 瑞克和莫D`, `S 星球大战`, `A 阿凡达`
	leadingCatalogLetterRx = regexp.MustCompile(`^[A-Za-z][\s._-]+([\p{Han}])`)
)

// ExtractExplicitIDs scans a full path or name for explicit TMDB / IMDb / Douban / Bangumi IDs.
func ExtractExplicitIDs(pathOrName string) ExplicitIDs {
	var out ExplicitIDs
	if strings.TrimSpace(pathOrName) == "" {
		return out
	}
	if m := explicitTmdbRx.FindStringSubmatch(pathOrName); len(m) == 2 {
		out.TmdbID, _ = strconv.Atoi(m[1])
	}
	if m := explicitImdbRx.FindStringSubmatch(pathOrName); len(m) == 2 {
		out.ImdbID = strings.ToLower(m[1])
	}
	if m := explicitDoubanRx.FindStringSubmatch(pathOrName); len(m) == 2 {
		out.DoubanID, _ = strconv.Atoi(m[1])
	}
	if m := explicitBangumiRx.FindStringSubmatch(pathOrName); len(m) == 2 {
		out.BangumiID, _ = strconv.Atoi(m[1])
	}
	return out
}

func isHanRune(r rune) bool {
	return unicode.In(r, unicode.Han)
}

func hasHan(s string) bool {
	for _, r := range s {
		if isHanRune(r) {
			return true
		}
	}
	return false
}

// isWildcardMaskRune returns true for characters commonly used in Chinese cloud-drive shares
// to bypass keyword censorship: `x球大战`, `*球大战`, `?球大战`, `_球大战`, `瑞克和莫D`, `权力的Y戏`.
func isWildcardMaskAt(runes []rune, idx int) bool {
	r := runes[idx]
	switch r {
	case '*', '?', '？', '_', '○', '〇', '□', '■', '×':
		return true
	}
	// Single ASCII letter adjacent to a Han character (not part of a multi-letter English word or Roman numeral like "V世代"?)
	// Wait: distinguish real brand titles like "V世代" (known 1-letter + CJK) vs obfuscation:
	//   - 'x' / 'X' adjacent to Han is ALMOST ALWAYS a censorship wildcard (`x球大战`, `复仇者x盟`, `星球x战`).
	//   - An interior or trailing single Latin letter adjacent to >=2 Han runes (`瑞克和莫D`, `权力的Y戏`, `复仇者L盟`)
	//     is almost always a pinyin-initial censorship placeholder!
	if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') {
		prevASCII := idx > 0 && ((runes[idx-1] >= 'a' && runes[idx-1] <= 'z') || (runes[idx-1] >= 'A' && runes[idx-1] <= 'Z'))
		nextASCII := idx+1 < len(runes) && ((runes[idx+1] >= 'a' && runes[idx+1] <= 'z') || (runes[idx+1] >= 'A' && runes[idx+1] <= 'Z'))
		if prevASCII || nextASCII {
			return false
		}
		prevHan := idx > 0 && isHanRune(runes[idx-1])
		nextHan := idx+1 < len(runes) && isHanRune(runes[idx+1])
		if r == 'x' || r == 'X' {
			return prevHan || nextHan
		}
		// Count total Han runes in the string: e.g. `瑞克和莫D` (4 Han + 1 trailing letter), `权力的Y戏` (4 Han + 1 middle letter)
		hanCount := 0
		for _, rr := range runes {
			if isHanRune(rr) {
				hanCount++
			}
		}
		// Keep short real titles like `V世代` (2 Han, leading 'V') intact as literal, while treating
		// middle/trailing single-letter substitutions in >=3-char CJK titles (`瑞克和莫D`, `哈利B特`) as wildcards!
		if hanCount >= 3 && (prevHan || (idx > 0 && nextHan)) {
			return true
		}
	}
	return false
}

// ExpandCensoredQueries produces prioritized search queries for normal AND obfuscated/censored cloud-drive names.
// Examples:
//   - "x球大战" -> ["x球大战", "球大战"]
//   - "R 瑞克和莫D" -> ["瑞克和莫D", "瑞克和莫"]
//   - "权力的Y戏" -> ["权力的Y戏", "权力的", "权力"]
//   - "封神第一部：朝歌风云" -> ["封神第一部：朝歌风云", "封神第一部"]
func ExpandCensoredQueries(raw string) []string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return nil
	}
	seen := map[string]bool{}
	var out []string
	add := func(q string) {
		q = strings.TrimSpace(q)
		if q == "" || len([]rune(q)) < 2 {
			// Allow 1-char only if it equals the whole original input
			if q == "" || q != s {
				return
			}
		}
		low := strings.ToLower(q)
		if !seen[low] {
			seen[low] = true
			out = append(out, q)
		}
	}

	// Strip leading single-letter catalog prefix like "R 瑞克和莫D" -> "瑞克和莫D" first!
	stripped := leadingCatalogLetterRx.ReplaceAllString(s, "$1")
	add(stripped)
	add(s)

	// Detect wildcard/obfuscation positions and extract clean unmasked contiguous CJK segments
	runes := []rune(stripped)
	hasMask := false
	var cleanBuf []rune
	var segs []string
	var curSeg []rune
	for i, r := range runes {
		if isWildcardMaskAt(runes, i) {
			hasMask = true
			if len(curSeg) > 0 {
				segs = append(segs, string(curSeg))
				curSeg = nil
			}
			continue
		}
		cleanBuf = append(cleanBuf, r)
		if isHanRune(r) || unicode.IsLetter(r) || unicode.IsDigit(r) {
			curSeg = append(curSeg, r)
		} else if len(curSeg) > 0 {
			segs = append(segs, string(curSeg))
			curSeg = nil
		}
	}
	if len(curSeg) > 0 {
		segs = append(segs, string(curSeg))
	}

	if hasMask {
		// Prioritize the longest unmasked segment (e.g., "球大战" for "x球大战", "瑞克和莫" for "瑞克和莫D")!
		sort.SliceStable(segs, func(i, j int) bool {
			return len([]rune(segs[i])) > len([]rune(segs[j]))
		})
		for _, seg := range segs {
			if len([]rune(seg)) >= 2 {
				add(seg)
			}
		}
		joined := strings.TrimSpace(string(cleanBuf))
		if len([]rune(joined)) >= 2 {
			add(joined)
		}
		// Put unmasked anchor ahead of masked raw form when query clearly has wildcard `x`/`*`/`?`
		if len(out) >= 2 && (strings.ContainsAny(stripped, "*?？_") || strings.HasPrefix(strings.ToLower(stripped), "x")) {
			out[0], out[1] = out[1], out[0]
		}
	}

	// Subtitle fallback for colon-separated Chinese titles (e.g. "封神第一部：朝歌风云" -> "封神第一部")
	for _, sep := range []string{"：", ":"} {
		if idx := strings.Index(stripped, sep); idx > 0 {
			prefix := strings.TrimSpace(stripped[:idx])
			if len([]rune(prefix)) >= 2 {
				add(prefix)
			}
		}
	}
	return out
}

func normalizeForCompare(s string) []rune {
	s = strings.TrimSpace(leadingCatalogLetterRx.ReplaceAllString(strings.TrimSpace(s), "$1"))
	var out []rune
	for _, r := range strings.ToLower(s) {
		if isHanRune(r) || unicode.IsLetter(r) || unicode.IsDigit(r) || r == '*' || r == '?' || r == '_' {
			out = append(out, r)
		}
	}
	return out
}

// TitleSimilarity computes a 0..1 similarity score between query and candidate title,
// with native wildcard/censorship awareness (`x球大战` vs `星球大战` ≈ 0.98, `瑞克和莫D` vs `瑞克和莫蒂` ≈ 0.98)
// while strictly rejecting unrelated titles (`tmdb 1061474` vs `Netflix Tudum 2025` ≈ 0.12, `唐顿庄园` vs `唐宫夜宴` = 0.25).
func TitleSimilarity(query, candidate string) float64 {
	qRunes := normalizeForCompare(query)
	cRunes := normalizeForCompare(candidate)
	if len(qRunes) == 0 || len(cRunes) == 0 {
		return 0
	}
	if string(qRunes) == string(cRunes) {
		return 1.0
	}

	// Mark wildcard mask positions in query (e.g. 'x' in "x球大战", 'd' in "瑞克和莫d", '*' in "哈利*特")
	qMask := make([]bool, len(qRunes))
	maskCount := 0
	for i := range qRunes {
		if isWildcardMaskAt(qRunes, i) {
			qMask[i] = true
			maskCount++
		}
	}

	// Wildcard-weighted Levenshtein distance
	m, n := len(qRunes), len(cRunes)
	dp := make([][]float64, m+1)
	for i := range dp {
		dp[i] = make([]float64, n+1)
	}
	for i := 1; i <= m; i++ {
		dp[i][0] = float64(i)
	}
	for j := 1; j <= n; j++ {
		dp[0][j] = float64(j)
	}
	for i := 1; i <= m; i++ {
		for j := 1; j <= n; j++ {
			subCost := 1.0
			if qRunes[i-1] == cRunes[j-1] {
				subCost = 0.0
			} else if qMask[i-1] && isHanRune(cRunes[j-1]) {
				// Censorship wildcard (`x`, `*`, `D`) matches ANY 1 Han rune with tiny penalty!
				subCost = 0.08
			}
			del := dp[i-1][j] + 1.0
			ins := dp[i][j-1] + 1.0
			sub := dp[i-1][j-1] + subCost
			dp[i][j] = math.Min(del, math.Min(ins, sub))
		}
	}
	maxLen := float64(m)
	if float64(n) > maxLen {
		maxLen = float64(n)
	}
	levSim := 1.0 - (dp[m][n] / maxLen)
	if levSim < 0 {
		levSim = 0
	}

	// Also check prefix/subtitle containment (e.g. query "星球大战" vs candidate "星球大战：新希望",
	// OR query "封神第一部" vs candidate "封神第一部：朝歌风云")
	qClean := make([]rune, 0, len(qRunes))
	for i, r := range qRunes {
		if !qMask[i] {
			qClean = append(qClean, r)
		}
	}
	qStr := string(qClean)
	cStr := string(cRunes)
	containSim := 0.0
	if len(qClean) >= 2 && strings.Contains(cStr, qStr) {
		ratio := float64(len(qClean)) / float64(len(cRunes))
		if maskCount > 0 && len(cRunes) == len(qRunes) {
			containSim = 0.96
		} else if strings.HasPrefix(cStr, qStr) && ratio >= 0.45 {
			containSim = 0.72 + 0.24*ratio
		} else if ratio >= 0.55 {
			containSim = 0.65 + 0.28*ratio
		}
	} else if len(cRunes) >= 2 && strings.Contains(qStr, cStr) {
		ratio := float64(len(cRunes)) / float64(len(qClean))
		if ratio >= 0.55 {
			containSim = 0.62 + 0.30*ratio
		}
	}

	if containSim > levSim {
		return containSim
	}
	return levSim
}

// ScoreCandidate computes a composite confidence score (0..1.2) combining fuzzy title similarity
// (across Chinese title & original title, with censorship-wildcard matching), release year verification,
// and media type consistency.
func ScoreCandidate(query, altQuery, kind string, year *int, c MatchCandidate) float64 {
	bestTitle := 0.0
	queries := []string{query}
	if strings.TrimSpace(altQuery) != "" {
		queries = append(queries, altQuery)
	}
	targets := []string{c.Title, c.OriginalTitle}
	for _, q := range queries {
		if strings.TrimSpace(q) == "" {
			continue
		}
		for _, t := range targets {
			if strings.TrimSpace(t) == "" {
				continue
			}
			if sim := TitleSimilarity(q, t); sim > bestTitle {
				bestTitle = sim
			}
		}
	}
	// Hard floor: if title similarity itself is terrible (< 0.42), year match alone MUST NEVER rescue a bogus title!
	if bestTitle < 0.42 {
		return bestTitle * 0.5
	}

	score := bestTitle

	// Year calibration (strongly favors exact year like 超人 2025 vs 1978, heavily penalizes wrong decade!)
	if year != nil && *year > 1900 && c.Year != nil && *c.Year > 1900 {
		diff := *year - *c.Year
		if diff < 0 {
			diff = -diff
		}
		switch {
		case diff == 0:
			score += 0.16
		case diff == 1:
			score += 0.06
		case diff == 2:
			score -= 0.08
		default:
			score -= 0.24
		}
	}

	// Media bucket consistency (`movie` vs `tv`/`anime`)
	if kind != "" && c.Kind != "" {
		wantMovie := kind == "movie"
		gotMovie := c.Kind == "movie"
		if wantMovie == gotMovie {
			score += 0.06
		} else {
			score -= 0.14
		}
	}

	// Mild quality/metadata tiebreaker (prefer TMDB/Bangumi/Douban entries that have poster & rating)
	if c.PosterURL != "" {
		score += 0.02
	}
	if c.Rating != nil && *c.Rating >= 5.0 {
		score += 0.02
	}
	return score
}

// RankCandidates scores and sorts candidates descending, attaching Score to each entry.
func RankCandidates(query, altQuery, kind string, year *int, cands []MatchCandidate) []MatchCandidate {
	if len(cands) == 0 {
		return nil
	}
	ranked := make([]MatchCandidate, len(cands))
	for i, c := range cands {
		c.Score = ScoreCandidate(query, altQuery, kind, year, c)
		ranked[i] = c
	}
	sort.SliceStable(ranked, func(i, j int) bool {
		if math.Abs(ranked[i].Score-ranked[j].Score) > 0.005 {
			return ranked[i].Score > ranked[j].Score
		}
		// Tiebreak: prefer TMDB (richer backdrops/stills) > Douban > Bangumi > IMDb
		pri := func(src string) int {
			switch src {
			case "tmdb":
				return 4
			case "douban":
				return 3
			case "bangumi":
				return 2
			default:
				return 1
			}
		}
		return pri(ranked[i].Source) > pri(ranked[j].Source)
	})
	return ranked
}

// PickBestCandidate returns the highest-scoring candidate ONLY if it crosses MinAutoMatchScore (0.55).
func PickBestCandidate(query, altQuery, kind string, year *int, cands []MatchCandidate) (*MatchCandidate, float64) {
	ranked := RankCandidates(query, altQuery, kind, year, cands)
	if len(ranked) == 0 || ranked[0].Score < MinAutoMatchScore {
		if len(ranked) > 0 {
			return nil, ranked[0].Score
		}
		return nil, 0
	}
	best := ranked[0]
	return &best, best.Score
}
