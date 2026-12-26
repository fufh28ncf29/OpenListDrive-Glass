// Wildcard-aware fuzzy title matching, censored Chinese cloud-drive query expansion
// (including embedded multi-letter pinyin obfuscations like `疑犯zhui踪`, `士兵t击`, `怪丨奇w语`,
// `x球大战`, `R 瑞克和莫D`), and explicit media ID extraction
// (adapted from MoviePilot, FuzzySharp & Filmly/网易爆米花 principles).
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
	// MinAutoMatchScore prevents garbage auto-matches (such as scraping "tmdb-1061474" -> "Netflix Tudum 2025",
	// "疑犯zhui踪" -> "Case 0212", or "唐顿庄园" -> "唐宫夜宴").
	MinAutoMatchScore = 0.55
)

var (
	explicitTmdbRx    = regexp.MustCompile(`(?i)(?:^|[\s._\-\[\({/])tmdb(?:id)?[\s._:=\-]+(\d{2,9})(?:$|[\s._\-\]\)}/])`)
	explicitImdbRx    = regexp.MustCompile(`(?i)(?:^|[\s._\-\[\({/])(tt\d{6,9})(?:$|[\s._\-\]\)}/])`)
	explicitDoubanRx  = regexp.MustCompile(`(?i)(?:^|[\s._\-\[\({/])douban(?:id)?[\s._:=\-]+(\d{5,10})(?:$|[\s._\-\]\)}/])`)
	explicitBangumiRx = regexp.MustCompile(`(?i)(?:^|[\s._\-\[\({/])(?:bgm|bangumi)(?:id)?[\s._:=\-]+(\d{2,8})(?:$|[\s._\-\]\)}/])`)

	// Leading single-letter cloud-drive catalog index prefix, e.g. `R 瑞克和莫D`, `S 星球大战`, `A 阿凡达`
	leadingCatalogLetterRx = regexp.MustCompile(`^[A-Za-z][\s._-]+([\p{Han}])`)

	// Standard Mandarin Pinyin syllable matcher (recognizes `zhui`, `biao`, `nian`, `you`, `tu`, `wu`, `xing`, etc.
	// while rejecting non-pinyin English acronyms like `hbo`, `bbc`, `nhk`, `tvb`, `imax`, `vip`, `cctv`).
	pinyinSyllableRx = regexp.MustCompile(`^(?:zh|ch|sh|[bpmfdtnlgkhjqxzcsryw])?(?:iang|iong|uang|ang|eng|ing|ong|uai|iao|ian|uan|van|ai|ei|ui|ao|ou|iu|ie|ve|er|an|en|in|un|vn|ia|ua|uo|a|o|e|i|u|v)$`)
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

func isASCIILetter(r rune) bool {
	return (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z')
}

func isObfuscationSep(r rune) bool {
	switch r {
	case '丨', '｜', '|', '·', '•', '—', '～', '~', '／', '/':
		return true
	}
	return false
}

func isExplicitMaskSymbol(r rune) bool {
	switch r {
	case '*', '?', '？', '_', '○', '〇', '□', '■', '×':
		return true
	}
	return false
}

func isPinyinSyllable(s string) bool {
	low := strings.ToLower(s)
	if len(low) < 2 || len(low) > 6 {
		return false
	}
	return pinyinSyllableRx.MatchString(low)
}

// stripInlineObfuscators cleans cloud-drive censorship dividers inserted inside CJK titles
// (e.g. `怪丨奇w语` -> `怪奇w语`, `星|球|大|战` -> `星球大战`, `R 瑞克和莫D` -> `瑞克和莫D`).
func stripInlineObfuscators(raw string) string {
	s := strings.TrimSpace(leadingCatalogLetterRx.ReplaceAllString(strings.TrimSpace(raw), "$1"))
	if !hasHan(s) {
		return s
	}
	runes := []rune(s)
	out := make([]rune, 0, len(runes))
	for i, r := range runes {
		if isObfuscationSep(r) {
			prevWord := i > 0 && (isHanRune(runes[i-1]) || isASCIILetter(runes[i-1]))
			nextWord := i+1 < len(runes) && (isHanRune(runes[i+1]) || isASCIILetter(runes[i+1]))
			if prevWord && nextWord {
				continue
			}
		}
		out = append(out, r)
	}
	return strings.TrimSpace(string(out))
}

type queryToken struct {
	literal  rune
	wildcard bool
	hint     string // original masked ASCII/pinyin text (e.g. "zhui", "t", "w", "x")
}

// tokenizeQuery turns a normalized query into comparable tokens, collapsing Chinese cloud-drive
// censorship wildcards AND embedded pinyin syllables into single wildcard tokens:
//   - `疑犯zhui踪` -> [`疑`, `犯`, *, `踪`]  (4 tokens! matches `疑犯追踪` at 0.98!)
//   - `士兵t击`    -> [`士`, `兵`, *, `击`]  (4 tokens! matches `士兵突击` at 0.98!)
//   - `怪丨奇w语`  -> [`怪`, `奇`, *, `语`]  (4 tokens! matches `怪奇物语` at 0.98!)
//   - `x球大战`    -> [*, `球`, `大`, `战`]  (4 tokens! matches `星球大战` at 0.98!)
//   - `R 瑞克和莫D` -> [`瑞`, `克`, `和`, `莫`, *] (5 tokens! matches `瑞克和莫蒂` at 0.98!)
//   - `V世代`      -> [`v`, `世`, `代`]     (protected! leading single non-'x' letter with 2 Han)
func tokenizeQuery(raw string) ([]queryToken, bool) {
	cleaned := stripInlineObfuscators(raw)
	runes := []rune(strings.ToLower(cleaned))

	hanCount := 0
	for _, r := range runes {
		if isHanRune(r) {
			hanCount++
		}
	}

	var tokens []queryToken
	hasMask := false
	for i := 0; i < len(runes); {
		r := runes[i]
		if isExplicitMaskSymbol(r) {
			tokens = append(tokens, queryToken{wildcard: true, hint: string(r)})
			hasMask = true
			i++
			continue
		}
		if isASCIILetter(r) {
			j := i
			for j < len(runes) && isASCIILetter(runes[j]) {
				j++
			}
			word := string(runes[i:j])
			prevHan := i > 0 && isHanRune(runes[i-1])
			nextHan := j < len(runes) && isHanRune(runes[j])

			treatAsWildcard := false
			if hanCount >= 2 {
				switch {
				// 1. Embedded right between two Han characters: `疑犯zhui踪`, `士兵t击`, `怪奇w语`, `权力的you戏`
				case prevHan && nextHan && len(word) <= 6 && (len(word) == 1 || isPinyinSyllable(word)):
					treatAsWildcard = true
				// 2. Leading `x` before Han (`x球大战`) or leading pinyin syllable (`xing球大战`)
				case !prevHan && nextHan && i == 0 && (word == "x" || (len(word) >= 2 && len(word) <= 6 && isPinyinSyllable(word))):
					treatAsWildcard = true
				// 3. Trailing single letter after >=3 Han (`瑞克和莫D`) or trailing pinyin syllable (`庆余nian`, `狂biao`)
				case prevHan && !nextHan && ((len(word) == 1 && (hanCount >= 3 || word == "x")) || (len(word) >= 2 && len(word) <= 6 && isPinyinSyllable(word))):
					treatAsWildcard = true
				}
			}

			if treatAsWildcard {
				tokens = append(tokens, queryToken{wildcard: true, hint: word})
				hasMask = true
			} else {
				for _, ch := range word {
					tokens = append(tokens, queryToken{literal: ch})
				}
			}
			i = j
			continue
		}
		if isHanRune(r) || unicode.IsLetter(r) || unicode.IsDigit(r) {
			tokens = append(tokens, queryToken{literal: r})
		}
		i++
	}
	return tokens, hasMask
}

// ExpandCensoredQueries produces prioritized search queries for normal AND obfuscated/censored cloud-drive names.
// Examples:
//   - "疑犯zhui踪" -> ["疑犯", "疑犯踪", "疑犯zhui踪"]
//   - "士兵t击"    -> ["士兵", "士兵击", "士兵t击"]
//   - "怪丨奇w语"  -> ["怪奇", "怪奇语", "怪奇w语"]
//   - "x球大战"    -> ["球大战", "x球大战"]
//   - "R 瑞克和莫D" -> ["瑞克和莫", "瑞克和莫D"]
//   - "老爸老妈烂漫史" -> ["老爸老妈烂漫史", "老爸老妈"]
func ExpandCensoredQueries(raw string) []string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return nil
	}
	stripped := stripInlineObfuscators(s)
	tokens, hasMask := tokenizeQuery(stripped)

	seen := map[string]bool{}
	var out []string
	add := func(q string) {
		q = strings.TrimSpace(q)
		if q == "" {
			return
		}
		if len([]rune(q)) < 2 && q != s {
			return
		}
		low := strings.ToLower(q)
		if !seen[low] {
			seen[low] = true
			out = append(out, q)
		}
	}

	if hasMask {
		// Extract contiguous unmasked segments (e.g. `疑犯zhui踪` -> ["疑犯", "踪"]; `x球大战` -> ["球大战"])
		var segs []string
		var cur []rune
		var joined []rune
		for _, tk := range tokens {
			if tk.wildcard {
				if len(cur) > 0 {
					segs = append(segs, string(cur))
					cur = nil
				}
				continue
			}
			cur = append(cur, tk.literal)
			joined = append(joined, tk.literal)
		}
		if len(cur) > 0 {
			segs = append(segs, string(cur))
		}
		// Prioritize the longest clean unmasked anchor FIRST (both TMDB & Douban immediately return the real show!)
		sort.SliceStable(segs, func(i, j int) bool {
			return len([]rune(segs[i])) > len([]rune(segs[j]))
		})
		for _, seg := range segs {
			if len([]rune(seg)) >= 2 {
				add(seg)
			}
		}
		if len(joined) >= 2 {
			add(string(joined))
		}
		add(stripped)
		add(s)
	} else {
		add(stripped)
		add(s)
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

	// Typo-resilient prefix fallback for long pure-CJK titles (>= 5 Han chars, e.g. `老爸老妈烂漫史` -> `老爸老妈`)
	if !hasMask && hasHan(stripped) {
		hanRunes := make([]rune, 0, len(stripped))
		for _, r := range stripped {
			if isHanRune(r) {
				hanRunes = append(hanRunes, r)
			}
		}
		if len(hanRunes) >= 5 {
			add(string(hanRunes[:4]))
		}
	}
	return out
}

func normalizeForCompare(s string) []rune {
	s = stripInlineObfuscators(s)
	var out []rune
	for _, r := range strings.ToLower(s) {
		if isHanRune(r) || unicode.IsLetter(r) || unicode.IsDigit(r) || r == '*' || r == '?' || r == '_' {
			out = append(out, r)
		}
	}
	return out
}

// TitleSimilarity computes a 0..1 similarity score between query and candidate title,
// with native wildcard & embedded-pinyin censorship awareness:
//   - `疑犯zhui踪` vs `疑犯追踪` ≈ 0.98 (while vs `Case 0212` ≈ 0.04!)
//   - `士兵t击`    vs `士兵突击` ≈ 0.98
//   - `怪丨奇w语`  vs `怪奇物语` ≈ 0.98
//   - `x球大战`    vs `星球大战` ≈ 0.98
//   - `R 瑞克和莫D` vs `瑞克和莫蒂` ≈ 0.98
//   - `X战警`      vs `X战警`    = 1.00 (exact match preserved!)
//   - `tmdb-1061474` vs `Netflix Tudum 2025` ≈ 0.12 (strictly rejected!)
func TitleSimilarity(query, candidate string) float64 {
	qRaw := normalizeForCompare(query)
	cRunes := normalizeForCompare(candidate)
	if len(qRaw) == 0 || len(cRunes) == 0 {
		return 0
	}
	if string(qRaw) == string(cRunes) {
		return 1.0
	}

	qTokens, hasMask := tokenizeQuery(query)
	if len(qTokens) == 0 {
		return 0
	}

	// Token-level wildcard-weighted Levenshtein distance:
	// Each embedded pinyin token (`zhui`, `t`, `w`, `x`, `D`) is ONE single token matching ONE Han rune at cost 0.08!
	m, n := len(qTokens), len(cRunes)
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
		tk := qTokens[i-1]
		for j := 1; j <= n; j++ {
			subCost := 1.0
			if !tk.wildcard && tk.literal == cRunes[j-1] {
				subCost = 0.0
			} else if tk.wildcard && isHanRune(cRunes[j-1]) {
				// Censorship wildcard (`zhui`, `t`, `w`, `x`, `D`, `*`) matches ANY 1 Han rune with tiny penalty!
				subCost = 0.08
			} else if tk.wildcard {
				// Do NOT let a CJK censorship wildcard lazily match random English/digits (e.g. `Case 0212`)!
				subCost = 0.85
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
	qClean := make([]rune, 0, len(qTokens))
	for _, tk := range qTokens {
		if !tk.wildcard {
			qClean = append(qClean, tk.literal)
		}
	}
	qStr := string(qClean)
	cStr := string(cRunes)
	containSim := 0.0
	if len(qClean) >= 2 && strings.Contains(cStr, qStr) {
		ratio := float64(len(qClean)) / float64(len(cRunes))
		if hasMask && len(cRunes) == len(qTokens) {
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
