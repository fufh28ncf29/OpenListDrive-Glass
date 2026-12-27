// Ported & adapted from:
// 1. jxxghp/MoviePilot (`app/domain/meta/metavideo.py` & `app/domain/meta/metaanime.py` — GPLv3, personal self-use)
//    - Chinese cloud-drive pack & release noise stripping (`11季全`, `全1-4季`, `76集全`, `未删减版`, `国粤双语`, CRC32, file sizes, PT groups)
//    - Bilingual slash title splitting (`葬送的芙莉莲 / Sousou no Frieren`), Anime fansub bracket recovery & OVA/SP detection
// 2. LandonLi/openlist_scraper (MIT License)
//    - `resources/default_rules.json`, `ScannerService.ts` (parseSeasonToken, buildDirectoryResolveHints, executeBatch)
//    - `OpenListSource.ts` (`/api/fs/batch_rename`, `/api/fs/rename`, `/api/fs/put`)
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
	"unicode"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/scraper"
	ptn "github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/thirdparty/ptn"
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
	Skip        bool                `json:"skip"`
	MediaType   string              `json:"media_type"` // movie | tv | anime
	SeriesName  string              `json:"series_name"`
	AltTitle    string              `json:"alt_title,omitempty"` // Secondary bilingual title (e.g. English original when folder is Chinese)
	Season      int                 `json:"season"`
	Episode     int                 `json:"episode"`
	EndEpisode  int                 `json:"end_episode,omitempty"` // Multi-episode range e.g. S01E01-E02
	Year        string              `json:"year,omitempty"`
	QualityTag  string              `json:"quality_tag,omitempty"`
	RuleID      string              `json:"rule_id"`
	ExplicitIDs scraper.ExplicitIDs `json:"explicit_ids,omitempty"`
}

type RenamePlanItem struct {
	DirPath        string `json:"dir_path"`
	OldPath        string `json:"old_path"`
	NewPath        string `json:"new_path"`
	SrcName        string `json:"src_name"`
	NewName        string `json:"new_name"`
	IsDir          bool   `json:"is_dir,omitempty"`
	IsSidecar      bool   `json:"is_sidecar"`
	MediaType      string `json:"media_type"`
	CanonicalTitle string `json:"canonical_title"`
	Year           string `json:"year,omitempty"`
	Season         int    `json:"season,omitempty"`
	Episode        int    `json:"episode,omitempty"`
}

type ApplyResult struct {
	Renamed     int         `json:"renamed"`
	Failed      int         `json:"failed"`
	RenamedDirs [][2]string `json:"renamed_dirs,omitempty"`
	Errors      []string    `json:"errors,omitempty"`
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

	// Ported from MoviePilot metavideo.py + metaanime.py + openlist_scraper ScannerService.ts
	seasonFolderRx1    = regexp.MustCompile(`(?i)^s(?:eason)?[\s._-]*0*(\d{1,2})(?:$|[\s._\-(（【\[])`)
	seasonFolderRx2    = regexp.MustCompile(`^第?\s*0*(\d{1,2})\s*季(?:$|[\s._\-(（【\[全更完])`)
	seasonFolderCnRx   = regexp.MustCompile(`^第\s*([一二三四五六七八九十两]{1,3})\s*季(?:$|[\s._\-(（【\[全更完])`)
	gluedSeasonDirRx   = regexp.MustCompile(`(?i)^(.+?)(?:[\s._+-]*)(?:S(?:eason)?[\s._-]*0*(\d{1,2})|第\s*0*(\d{1,2}|[一二三四五六七八九十两]{1,3})\s*季)(?:$|[\s._+\-(（【\[])`)
	specialFolderRx    = regexp.MustCompile(`(?i)^(specials?|sp|ova|oad|oav|extras?|bonus|特别篇|番外篇?|特典|花絮)$`)

	// Explicit metadata-only folder (e.g. `tmdb-1061474`, `{tmdbid=1061474}`, `tt5950044`, `douban-123456`)
	metadataOnlyDirRx = regexp.MustCompile(`(?i)^[\s._\-\[\({]*(?:tmdb(?:id)?[\s._:=\-]*\d+|douban(?:id)?[\s._:=\-]*\d+|(?:bgm|bangumi)(?:id)?[\s._:=\-]*\d+|tt\d{6,9})[\s._\-\]\)}]*$`)
	// Collection wrapper folders (e.g. `x球大战合集`, `哈利波特系列`, `漫威电影全集`, `Star Wars Collection`)
	collectionWrapRx = regexp.MustCompile(`(?i)(?:电影)?(?:大?合集|全集|系列|三部曲|四部曲|五部曲|部曲|套装|collections?|anthology|trilogy|complete\s+collection)$`)
	// Generic non-title library bucket folders (NEVER treated as movie/show title and NEVER auto-renamed!)
	genericBucketSet = map[string]bool{
		"我的视频": true, "视频": true, "电影": true, "电视剧": true, "剧集": true, "美剧": true, "英剧": true, "日剧": true, "韩剧": true, "国产剧": true,
		"动漫": true, "番剧": true, "动画": true, "纪录片": true, "影视": true, "影视库": true, "片库": true, "媒体库": true,
		"来自：分享": true, "来自:分享": true, "分享": true, "转存": true, "收藏": true, "下载": true, "新建文件夹": true,
		"movies": true, "movie": true, "tv": true, "tv shows": true, "tvshows": true, "shows": true, "series": true,
		"anime": true, "videos": true, "video": true, "media": true, "cinema": true, "downloads": true, "download": true,
		"share": true, "shares": true, "incoming": true, "bt": true, "pt": true, "bdmv": true, "stream": true,
	}

	// Skip non-episode extras/samples/trailers (ported from MoviePilot)
	skipExtraRx = regexp.MustCompile(`(?i)(?:^|[.\s_\-\[\(])(sample|trailer|teaser|ncop\d*|nced\d*|menu\d*|pv\d*|cm\d*|预告片?|花絮|片花|特典映像)(?:$|[.\s_\]\)])`)

	// Ported from openlist_scraper/resources/default_rules.json + MoviePilot metavideo.py/metaanime.py
	stdTVSERx         = regexp.MustCompile(`(?i)(?:^|[^A-Za-z0-9])S(\d{1,2})[.\s_-]?E(\d{1,4})(?:[\s._-]*E?(\d{1,4}))?(?:$|[^A-Za-z0-9])`)
	stdTVXRx          = regexp.MustCompile(`(?i)^(?P<title>.+?)[.\s_-]+(?P<season>\d{1,2})x(?P<episode>\d{1,3})\b`)
	cnEpisodeRx       = regexp.MustCompile(`(?i)^(?P<title>.*?)第\s*0*(?P<episode>\d{1,4}|[一二三四五六七八九十百零两]{1,5})\s*[集话話回]`)
	specialEpRx       = regexp.MustCompile(`(?i)^(?P<title>.*?)(?:^|[.\s_\-\[\(])(?:OVA|OAD|SP)\s*0*(?P<episode>\d{1,3})(?:v\d)?(?:$|[.\s_\]\)])`)
	epOnlyRx          = regexp.MustCompile(`(?i)^(?P<title>.*?)(?:^|[.\s_\-\[\(])(?:EP?|第)\s*0*(?P<episode>\d{1,4})(?:v\d)?(?:[集话話]|$|[.\s_\]\)])`)
	animeFansubRx     = regexp.MustCompile(`^(?:[\[【][^\]】]+[\]】][\s._-]*)+(?P<title>[^\[\]【】]+?)[\s._-]+(?:-\s*)?[\[【]?(?P<episode>\d{2,4})(?:v\d)?[\]】]?(?:\s|\[|【|\.|$)`)
	animeBracketEpRx  = regexp.MustCompile(`^(?:[\[【][^\]】]+[\]】][\s._-]*)[\[【](?P<title>[^\]】]+)[\]】][\s._-]*[\[【](?P<episode>\d{2,4})(?:v\d)?[\]】]`)
	simpleDashEpRx    = regexp.MustCompile(`^(?P<title>.+?)[\s._]+-[\s._]+(?P<episode>\d{1,4})(?:v\d)?(?:\s|\[|【|\(|$)`)
	bareNumberEpRx    = regexp.MustCompile(`^(?:E|EP)?0*(\d{1,4})(?:v\d)?$`)
	stdMovieParenRx   = regexp.MustCompile(`^(?P<title>.+?)[.\s_]*[\(（](?P<year>(?:19|20)\d{2})[\)）]`)
	anyParenYearRx    = regexp.MustCompile(`[\(（]((?:19|20)\d{2})[\)）]`)
	stdMovieYearRx    = regexp.MustCompile(`^(?P<title>.+?)[.\s_+\-]+(?P<year>(?:19|20)\d{2})(?:[.\s_+\-\[\(（]|$)`)
	trailingDashYrRx  = regexp.MustCompile(`[\s._+\-]+(?:19|20)\d{2}$`)
	seasonRangeRx     = regexp.MustCompile(`(?i)(?:^|[\s._+\-])S0*\d{1,2}\s*[-~到至]\s*S?0*\d{1,2}(?:$|[\s._+\-])`)
	yearRangeRx       = regexp.MustCompile(`((?:19|20)\d{2})\s*[-~]\s*(?:19|20)\d{2}`)
	crc32BracketRx    = regexp.MustCompile(`(?:\[[0-9A-Fa-f]{8}\]|\([0-9A-Fa-f]{8}\)|【[0-9A-Fa-f]{8}】)`)
	fileSizeNoiseRx   = regexp.MustCompile(`(?i)(?:^|[\s._+\[\(【])\d+(?:\.\d+)?\s*[MGT]i?B?(?:$|[\s._+\]\)】])`)
	websitePrefixRx   = regexp.MustCompile(`(?i)(?:https?://)?(?:www\.)?[a-z0-9-]+\.(?:com|cn|net|org|tv|cc|me|top|xyz|la)\b[\s._-]*`)
	qualityTagRx      = regexp.MustCompile(`(?i)\b(2160p|4K|1080p|720p|REMUX|BluRay|WEB-DL|HDR10\+?|DV|DoVi)\b`)
	// Release group signatures with @ or ￡ (e.g. `cXcY@FRDS`, `￡cXcY@FRDS`, `-LookLook`, `CMCT@CHD`)
	atReleaseSigRx    = regexp.MustCompile(`(?i)(?:[￡@][\w.\-]+|[\w.\-]+@[A-Za-z0-9.\-]+)`)
	explicitIDTagRx   = regexp.MustCompile(`(?i)(?:[\[\({]\s*)?(?:tmdb(?:id)?|douban(?:id)?|bgm(?:id)?|bangumi(?:id)?)\s*[:=_\-]?\s*\d+(?:\s*[\]\)}])?`)
	leadingCatalogRx  = regexp.MustCompile(`^[A-Za-z][\s._-]+([\p{Han}])`)
	// MoviePilot _name_nostring_re adapted for Go RE2: strips Chinese pack/season/episode counts, codecs, sources, PT groups,
	// update notices (`第2季更新`, `更新至...`), audio/subtitle specs (`内封简英字幕`, `杜比环绕声`, `无损`), and extra edition tags!
	cnPackNoiseRx     = regexp.MustCompile(`(?i)(?:第?\s*\d{1,2}\s*[-~到至]\s*\d{1,2}\s*季|全\s*\d{1,3}\s*季|\d{1,2}\s*季全|[一二三四五六七八九十两]{1,2}\s*季合?集|全\s*\d{1,4}\s*[集话話]|\d{1,4}\s*[集话話]全|第?\s*\d{1,2}\s*季更新中?|更新至[^\s/]*|更至[^\s/]*|连载中?|完结|最终季|全集|合集|日漫版|剧场版|未删减版?|导演剪辑版|加长版|重制版|修复版|蓝光原盘|蓝光版|原盘|超高清|高清|无水印|无损|杜比视界|杜比全景声|杜比环绕声|环绕声|全景声|国粤双语|国英双语|国语中字|英语中字|中英双字|中英字幕|简英字幕|双语字幕|特效字幕|内封简英字幕|内封简繁字幕|内封字幕|内嵌字幕|内封|内嵌|外挂字幕|简繁字幕|简体中字|繁体中字|中字|高码率?|★?\d*月?新番|日剧|美剧|韩剧|英剧|港剧|台剧|国产剧|电视剧|动画片|动漫)`)
	releaseGroupRx    = regexp.MustCompile(`(?i)-(?:FRDS|CHD|CMCT|WiKi|HDSky|HDChina|MTeam|OurBits|PTer|NTb|FLUX|SPARKS|SYNCOPY|ADE|HDS|TTG|HDHome|PuTao|BeAst|Bilibili|NF|AMZN|DSNP|ATVP|HMAX|CR|YYeTs|MZABI|PLAYWEB|EVO|RARBG|YTS|FGT|KOGi|LookLook)\b`)
	trailingCountryRx = regexp.MustCompile(`(?i)[\s._-]+(?:US|UK|AU|CA|CN|JP|KR|HK|TW)$`)
	releaseNoiseRx    = regexp.MustCompile(`(?i)(\[[^\]]*\]|【[^】]*】|\([^)]*\)|（[^）]*）|\b(2160p|4k|8k|1080p|1080i|720p|480p|uhd|remux|bluray|blu-ray|bdrip|web-dl|webdl|webrip|hdrip|hdtv|dvdrip|hevc|avc|x265|x264|h\.?265|h\.?264|av1|10bit|8bit|hdr10\+?|hdrvivid|hdr|sdr|dv|dovi|hlg|atmos|ddp5\.?1|ddp2\.?0|ddp|eac3|ac3|dts-?hd|dts|truehd|5\.1|7\.1|2\.0|lpcm|aac|flac|opus|chs|cht|gb|big5|subbed|repack|proper|uncut|extended|complete|internal|nf|amzn|dsnp|atvp|hmax|mp4|mkv|avi|ts|m2ts)\b)`)
	bracketGroupRx    = regexp.MustCompile(`(?:\[([^\]]+)\]|【([^】]+)】)`)
	bracketTagNoiseRx = regexp.MustCompile(`(?i)^(全\d|第?\d+[-~]\d+季|\d+季全|全集|合集|中字|中英|双语|国语|粤语|英语|日语|韩语|蓝光|高码|内封|内嵌|特效|字幕|1080p|2160p|4k|720p|\d+(\.\d+)?[gm]b?$|hdr|sdr|dv|remux|web-dl|webrip|bdrip|nf版|hevc|10bit|aac|flac|x265|x264|.*字幕[组社]|.*压制|.*搬运|lolihouse|nekomoe|anix|subsplease|erai-raws|vcb-studio|sweet\s*sub|lilith-raws|桜都|漫猫|悠哈|澄空|华盟|诸神|极影|千夏|北宇治|喵萌|幻樱|天月)`)
	illegalFileCharRx = regexp.MustCompile(`[\\/:*?"<>|]+`)
)

func containsCJK(s string) bool {
	for _, r := range s {
		if unicode.In(r, unicode.Han) {
			return true
		}
	}
	return false
}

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

func IsGenericBucketDir(name string) bool {
	return genericBucketSet[strings.ToLower(strings.TrimSpace(name))]
}

func IsMetadataOnlyDir(name string) bool {
	return metadataOnlyDirRx.MatchString(strings.TrimSpace(name))
}

func IsCollectionWrapperDir(name string) bool {
	n := strings.TrimSpace(name)
	return n != "" && collectionWrapRx.MatchString(n)
}

func isQualityOnlyDir(name string) bool {
	cleaned := CleanTitleFragment(name)
	if cleaned == "" {
		return true
	}
	// If cleaning stripped everything down to tiny numeric/punctuation junk (e.g. "5 1", "4k", "1080p")
	letters := 0
	for _, r := range cleaned {
		if unicode.In(r, unicode.Han) || unicode.IsLetter(r) {
			letters++
		}
	}
	return letters == 0
}

// ExtractDirHints walks UP to 4 ancestor levels from dirPath (stopping at mount root / generic library bucket)
// so deeply nested Chinese cloud-drive folders like:
//   - `/yidong/我的视频/超人(2025)/tmdb-1061474` -> seriesHint="超人" (skips ID-only folder `tmdb-1061474`!)
//   - `/夸克/来自：分享/R 瑞克和莫D 1-8季.../第一季（2013）全11集.../4K 内封简英字幕 杜比环绕声-无损...`
//     -> skips quality-only leaf, captures Season 1 from `第一季（2013）...`, captures `瑞克和莫D` from grandparent!
//   - `/夸克/我的视频/唐顿庄园+六季合集+cXcY@FRDS/唐顿庄园S06.Downton.Abbey.2015...`
//     -> captures Season 6 + `唐顿庄园`!
func ExtractDirHints(dirPath string) (seriesHint string, seasonHint int, hasSeasonHint bool) {
	cleanDir := path.Clean("/" + strings.TrimSpace(dirPath))
	if cleanDir == "/" {
		return "", 0, false
	}
	parts := strings.Split(strings.Trim(cleanDir, "/"), "/")
	// Never treat mount root (parts[0], e.g. "yidong", "夸克") as a media title when there are deeper segments
	minIdx := 0
	if len(parts) > 1 {
		minIdx = 1
	}

	steps := 0
	for i := len(parts) - 1; i >= minIdx && steps < 4; i-- {
		seg := strings.TrimSpace(parts[i])
		if seg == "" {
			continue
		}
		steps++
		if IsGenericBucketDir(seg) {
			break
		}
		// Skip metadata-only ID folder (`tmdb-1061474`, `{tmdbid=1061474}`, `tt5950044`) — ID is extracted separately!
		if IsMetadataOnlyDir(seg) {
			continue
		}
		// Pure season folder (`S01`, `Season 02`, `第一季（2013）全11集 内封+内嵌字幕 4K+1080P`)
		if s, ok := ParseSeasonToken(seg); ok {
			if !hasSeasonHint {
				hasSeasonHint = true
				seasonHint = s
			}
			continue
		}
		// Glued `<SeriesName>S06.Downton.Abbey...` / `好想做一次S01` (never match multi-season packs like `S01~S09`!)
		if !seasonRangeRx.MatchString(seg) {
			if m := gluedSeasonDirRx.FindStringSubmatch(seg); len(m) == 4 {
				sNum := 0
				if m[2] != "" {
					sNum, _ = strconv.Atoi(m[2])
				} else if m[3] != "" {
					sNum = parseChineseNumber(m[3])
				}
				if sNum > 0 && !hasSeasonHint {
					hasSeasonHint = true
					seasonHint = sNum
				}
				if candTitle := CleanTitleFragment(m[1]); candTitle != "" && seriesHint == "" {
					seriesHint = candTitle
				}
				continue
			}
		}
		// Quality/subtitle/codec-only folder (`4K 内封简英字幕 杜比环绕声-无损（BluRay.x265...）`)
		if isQualityOnlyDir(seg) {
			continue
		}
		if seriesHint == "" {
			if cleaned := CleanTitleFragment(seg); cleaned != "" {
				seriesHint = cleaned
			}
		}
		if seriesHint != "" && (hasSeasonHint || steps >= 2) {
			break
		}
	}
	return seriesHint, seasonHint, hasSeasonHint
}

// ExtractDirYear walks up from dirPath to find the closest release year in ancestor folders
// (supports both half-width `(2025)` and full-width `（2025）`).
func ExtractDirYear(dirPath string) string {
	cleanDir := path.Clean("/" + strings.TrimSpace(dirPath))
	if cleanDir == "/" {
		return ""
	}
	parts := strings.Split(strings.Trim(cleanDir, "/"), "/")
	minIdx := 0
	if len(parts) > 1 {
		minIdx = 1
	}
	for i := len(parts) - 1; i >= minIdx && len(parts)-1-i < 4; i-- {
		seg := strings.TrimSpace(parts[i])
		if IsGenericBucketDir(seg) {
			break
		}
		if y := extractYear(seg); y != "" {
			return y
		}
	}
	return ""
}

// Dotted bilingual releases often omit the " / " separator. Keep the Chinese
// installment number and only hand the Latin release tail to the scene parser.
var movieAliasRx = regexp.MustCompile(`^(.*?[\p{Han}）)0-9])[._ +]+([A-Za-z][A-Za-z0-9 ._'&:+-]+)// Ported & adapted from:
// 1. jxxghp/MoviePilot (`app/domain/meta/metavideo.py` & `app/domain/meta/metaanime.py` — GPLv3, personal self-use)
//    - Chinese cloud-drive pack & release noise stripping (`11季全`, `全1-4季`, `76集全`, `未删减版`, `国粤双语`, CRC32, file sizes, PT groups)
//    - Bilingual slash title splitting (`葬送的芙莉莲 / Sousou no Frieren`), Anime fansub bracket recovery & OVA/SP detection
// 2. LandonLi/openlist_scraper (MIT License)
//    - `resources/default_rules.json`, `ScannerService.ts` (parseSeasonToken, buildDirectoryResolveHints, executeBatch)
//    - `OpenListSource.ts` (`/api/fs/batch_rename`, `/api/fs/rename`, `/api/fs/put`)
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
	"unicode"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/scraper"
	ptn "github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/thirdparty/ptn"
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
	Skip        bool                `json:"skip"`
	MediaType   string              `json:"media_type"` // movie | tv | anime
	SeriesName  string              `json:"series_name"`
	AltTitle    string              `json:"alt_title,omitempty"` // Secondary bilingual title (e.g. English original when folder is Chinese)
	Season      int                 `json:"season"`
	Episode     int                 `json:"episode"`
	EndEpisode  int                 `json:"end_episode,omitempty"` // Multi-episode range e.g. S01E01-E02
	Year        string              `json:"year,omitempty"`
	QualityTag  string              `json:"quality_tag,omitempty"`
	RuleID      string              `json:"rule_id"`
	ExplicitIDs scraper.ExplicitIDs `json:"explicit_ids,omitempty"`
}

type RenamePlanItem struct {
	DirPath        string `json:"dir_path"`
	OldPath        string `json:"old_path"`
	NewPath        string `json:"new_path"`
	SrcName        string `json:"src_name"`
	NewName        string `json:"new_name"`
	IsDir          bool   `json:"is_dir,omitempty"`
	IsSidecar      bool   `json:"is_sidecar"`
	MediaType      string `json:"media_type"`
	CanonicalTitle string `json:"canonical_title"`
	Year           string `json:"year,omitempty"`
	Season         int    `json:"season,omitempty"`
	Episode        int    `json:"episode,omitempty"`
}

type ApplyResult struct {
	Renamed     int         `json:"renamed"`
	Failed      int         `json:"failed"`
	RenamedDirs [][2]string `json:"renamed_dirs,omitempty"`
	Errors      []string    `json:"errors,omitempty"`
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

	// Ported from MoviePilot metavideo.py + metaanime.py + openlist_scraper ScannerService.ts
	seasonFolderRx1    = regexp.MustCompile(`(?i)^s(?:eason)?[\s._-]*0*(\d{1,2})(?:$|[\s._\-(（【\[])`)
	seasonFolderRx2    = regexp.MustCompile(`^第?\s*0*(\d{1,2})\s*季(?:$|[\s._\-(（【\[全更完])`)
	seasonFolderCnRx   = regexp.MustCompile(`^第\s*([一二三四五六七八九十两]{1,3})\s*季(?:$|[\s._\-(（【\[全更完])`)
	gluedSeasonDirRx   = regexp.MustCompile(`(?i)^(.+?)(?:[\s._+-]*)(?:S(?:eason)?[\s._-]*0*(\d{1,2})|第\s*0*(\d{1,2}|[一二三四五六七八九十两]{1,3})\s*季)(?:$|[\s._+\-(（【\[])`)
	specialFolderRx    = regexp.MustCompile(`(?i)^(specials?|sp|ova|oad|oav|extras?|bonus|特别篇|番外篇?|特典|花絮)$`)

	// Explicit metadata-only folder (e.g. `tmdb-1061474`, `{tmdbid=1061474}`, `tt5950044`, `douban-123456`)
	metadataOnlyDirRx = regexp.MustCompile(`(?i)^[\s._\-\[\({]*(?:tmdb(?:id)?[\s._:=\-]*\d+|douban(?:id)?[\s._:=\-]*\d+|(?:bgm|bangumi)(?:id)?[\s._:=\-]*\d+|tt\d{6,9})[\s._\-\]\)}]*$`)
	// Collection wrapper folders (e.g. `x球大战合集`, `哈利波特系列`, `漫威电影全集`, `Star Wars Collection`)
	collectionWrapRx = regexp.MustCompile(`(?i)(?:电影)?(?:大?合集|全集|系列|三部曲|四部曲|五部曲|部曲|套装|collections?|anthology|trilogy|complete\s+collection)$`)
	// Generic non-title library bucket folders (NEVER treated as movie/show title and NEVER auto-renamed!)
	genericBucketSet = map[string]bool{
		"我的视频": true, "视频": true, "电影": true, "电视剧": true, "剧集": true, "美剧": true, "英剧": true, "日剧": true, "韩剧": true, "国产剧": true,
		"动漫": true, "番剧": true, "动画": true, "纪录片": true, "影视": true, "影视库": true, "片库": true, "媒体库": true,
		"来自：分享": true, "来自:分享": true, "分享": true, "转存": true, "收藏": true, "下载": true, "新建文件夹": true,
		"movies": true, "movie": true, "tv": true, "tv shows": true, "tvshows": true, "shows": true, "series": true,
		"anime": true, "videos": true, "video": true, "media": true, "cinema": true, "downloads": true, "download": true,
		"share": true, "shares": true, "incoming": true, "bt": true, "pt": true, "bdmv": true, "stream": true,
	}

	// Skip non-episode extras/samples/trailers (ported from MoviePilot)
	skipExtraRx = regexp.MustCompile(`(?i)(?:^|[.\s_\-\[\(])(sample|trailer|teaser|ncop\d*|nced\d*|menu\d*|pv\d*|cm\d*|预告片?|花絮|片花|特典映像)(?:$|[.\s_\]\)])`)

	// Ported from openlist_scraper/resources/default_rules.json + MoviePilot metavideo.py/metaanime.py
	stdTVSERx         = regexp.MustCompile(`(?i)(?:^|[^A-Za-z0-9])S(\d{1,2})[.\s_-]?E(\d{1,4})(?:[\s._-]*E?(\d{1,4}))?(?:$|[^A-Za-z0-9])`)
	stdTVXRx          = regexp.MustCompile(`(?i)^(?P<title>.+?)[.\s_-]+(?P<season>\d{1,2})x(?P<episode>\d{1,3})\b`)
	cnEpisodeRx       = regexp.MustCompile(`(?i)^(?P<title>.*?)第\s*0*(?P<episode>\d{1,4}|[一二三四五六七八九十百零两]{1,5})\s*[集话話回]`)
	specialEpRx       = regexp.MustCompile(`(?i)^(?P<title>.*?)(?:^|[.\s_\-\[\(])(?:OVA|OAD|SP)\s*0*(?P<episode>\d{1,3})(?:v\d)?(?:$|[.\s_\]\)])`)
	epOnlyRx          = regexp.MustCompile(`(?i)^(?P<title>.*?)(?:^|[.\s_\-\[\(])(?:EP?|第)\s*0*(?P<episode>\d{1,4})(?:v\d)?(?:[集话話]|$|[.\s_\]\)])`)
	animeFansubRx     = regexp.MustCompile(`^(?:[\[【][^\]】]+[\]】][\s._-]*)+(?P<title>[^\[\]【】]+?)[\s._-]+(?:-\s*)?[\[【]?(?P<episode>\d{2,4})(?:v\d)?[\]】]?(?:\s|\[|【|\.|$)`)
	animeBracketEpRx  = regexp.MustCompile(`^(?:[\[【][^\]】]+[\]】][\s._-]*)[\[【](?P<title>[^\]】]+)[\]】][\s._-]*[\[【](?P<episode>\d{2,4})(?:v\d)?[\]】]`)
	simpleDashEpRx    = regexp.MustCompile(`^(?P<title>.+?)[\s._]+-[\s._]+(?P<episode>\d{1,4})(?:v\d)?(?:\s|\[|【|\(|$)`)
	bareNumberEpRx    = regexp.MustCompile(`^(?:E|EP)?0*(\d{1,4})(?:v\d)?$`)
	stdMovieParenRx   = regexp.MustCompile(`^(?P<title>.+?)[.\s_]*[\(（](?P<year>(?:19|20)\d{2})[\)）]`)
	anyParenYearRx    = regexp.MustCompile(`[\(（]((?:19|20)\d{2})[\)）]`)
	stdMovieYearRx    = regexp.MustCompile(`^(?P<title>.+?)[.\s_+\-]+(?P<year>(?:19|20)\d{2})(?:[.\s_+\-\[\(（]|$)`)
	trailingDashYrRx  = regexp.MustCompile(`[\s._+\-]+(?:19|20)\d{2}$`)
	seasonRangeRx     = regexp.MustCompile(`(?i)(?:^|[\s._+\-])S0*\d{1,2}\s*[-~到至]\s*S?0*\d{1,2}(?:$|[\s._+\-])`)
	yearRangeRx       = regexp.MustCompile(`((?:19|20)\d{2})\s*[-~]\s*(?:19|20)\d{2}`)
	crc32BracketRx    = regexp.MustCompile(`(?:\[[0-9A-Fa-f]{8}\]|\([0-9A-Fa-f]{8}\)|【[0-9A-Fa-f]{8}】)`)
	fileSizeNoiseRx   = regexp.MustCompile(`(?i)(?:^|[\s._+\[\(【])\d+(?:\.\d+)?\s*[MGT]i?B?(?:$|[\s._+\]\)】])`)
	websitePrefixRx   = regexp.MustCompile(`(?i)(?:https?://)?(?:www\.)?[a-z0-9-]+\.(?:com|cn|net|org|tv|cc|me|top|xyz|la)\b[\s._-]*`)
	qualityTagRx      = regexp.MustCompile(`(?i)\b(2160p|4K|1080p|720p|REMUX|BluRay|WEB-DL|HDR10\+?|DV|DoVi)\b`)
	// Release group signatures with @ or ￡ (e.g. `cXcY@FRDS`, `￡cXcY@FRDS`, `-LookLook`, `CMCT@CHD`)
	atReleaseSigRx    = regexp.MustCompile(`(?i)(?:[￡@][\w.\-]+|[\w.\-]+@[A-Za-z0-9.\-]+)`)
	explicitIDTagRx   = regexp.MustCompile(`(?i)(?:[\[\({]\s*)?(?:tmdb(?:id)?|douban(?:id)?|bgm(?:id)?|bangumi(?:id)?)\s*[:=_\-]?\s*\d+(?:\s*[\]\)}])?`)
	leadingCatalogRx  = regexp.MustCompile(`^[A-Za-z][\s._-]+([\p{Han}])`)
	// MoviePilot _name_nostring_re adapted for Go RE2: strips Chinese pack/season/episode counts, codecs, sources, PT groups,
	// update notices (`第2季更新`, `更新至...`), audio/subtitle specs (`内封简英字幕`, `杜比环绕声`, `无损`), and extra edition tags!
	cnPackNoiseRx     = regexp.MustCompile(`(?i)(?:第?\s*\d{1,2}\s*[-~到至]\s*\d{1,2}\s*季|全\s*\d{1,3}\s*季|\d{1,2}\s*季全|[一二三四五六七八九十两]{1,2}\s*季合?集|全\s*\d{1,4}\s*[集话話]|\d{1,4}\s*[集话話]全|第?\s*\d{1,2}\s*季更新中?|更新至[^\s/]*|更至[^\s/]*|连载中?|完结|最终季|全集|合集|日漫版|剧场版|未删减版?|导演剪辑版|加长版|重制版|修复版|蓝光原盘|蓝光版|原盘|超高清|高清|无水印|无损|杜比视界|杜比全景声|杜比环绕声|环绕声|全景声|国粤双语|国英双语|国语中字|英语中字|中英双字|中英字幕|简英字幕|双语字幕|特效字幕|内封简英字幕|内封简繁字幕|内封字幕|内嵌字幕|内封|内嵌|外挂字幕|简繁字幕|简体中字|繁体中字|中字|高码率?|★?\d*月?新番|日剧|美剧|韩剧|英剧|港剧|台剧|国产剧|电视剧|动画片|动漫)`)
	releaseGroupRx    = regexp.MustCompile(`(?i)-(?:FRDS|CHD|CMCT|WiKi|HDSky|HDChina|MTeam|OurBits|PTer|NTb|FLUX|SPARKS|SYNCOPY|ADE|HDS|TTG|HDHome|PuTao|BeAst|Bilibili|NF|AMZN|DSNP|ATVP|HMAX|CR|YYeTs|MZABI|PLAYWEB|EVO|RARBG|YTS|FGT|KOGi|LookLook)\b`)
	trailingCountryRx = regexp.MustCompile(`(?i)[\s._-]+(?:US|UK|AU|CA|CN|JP|KR|HK|TW)$`)
	releaseNoiseRx    = regexp.MustCompile(`(?i)(\[[^\]]*\]|【[^】]*】|\([^)]*\)|（[^）]*）|\b(2160p|4k|8k|1080p|1080i|720p|480p|uhd|remux|bluray|blu-ray|bdrip|web-dl|webdl|webrip|hdrip|hdtv|dvdrip|hevc|avc|x265|x264|h\.?265|h\.?264|av1|10bit|8bit|hdr10\+?|hdrvivid|hdr|sdr|dv|dovi|hlg|atmos|ddp5\.?1|ddp2\.?0|ddp|eac3|ac3|dts-?hd|dts|truehd|5\.1|7\.1|2\.0|lpcm|aac|flac|opus|chs|cht|gb|big5|subbed|repack|proper|uncut|extended|complete|internal|nf|amzn|dsnp|atvp|hmax|mp4|mkv|avi|ts|m2ts)\b)`)
	bracketGroupRx    = regexp.MustCompile(`(?:\[([^\]]+)\]|【([^】]+)】)`)
	bracketTagNoiseRx = regexp.MustCompile(`(?i)^(全\d|第?\d+[-~]\d+季|\d+季全|全集|合集|中字|中英|双语|国语|粤语|英语|日语|韩语|蓝光|高码|内封|内嵌|特效|字幕|1080p|2160p|4k|720p|\d+(\.\d+)?[gm]b?$|hdr|sdr|dv|remux|web-dl|webrip|bdrip|nf版|hevc|10bit|aac|flac|x265|x264|.*字幕[组社]|.*压制|.*搬运|lolihouse|nekomoe|anix|subsplease|erai-raws|vcb-studio|sweet\s*sub|lilith-raws|桜都|漫猫|悠哈|澄空|华盟|诸神|极影|千夏|北宇治|喵萌|幻樱|天月)`)
	illegalFileCharRx = regexp.MustCompile(`[\\/:*?"<>|]+`)
)

func containsCJK(s string) bool {
	for _, r := range s {
		if unicode.In(r, unicode.Han) {
			return true
		}
	}
	return false
}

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

func IsGenericBucketDir(name string) bool {
	return genericBucketSet[strings.ToLower(strings.TrimSpace(name))]
}

func IsMetadataOnlyDir(name string) bool {
	return metadataOnlyDirRx.MatchString(strings.TrimSpace(name))
}

func IsCollectionWrapperDir(name string) bool {
	n := strings.TrimSpace(name)
	return n != "" && collectionWrapRx.MatchString(n)
}

func isQualityOnlyDir(name string) bool {
	cleaned := CleanTitleFragment(name)
	if cleaned == "" {
		return true
	}
	// If cleaning stripped everything down to tiny numeric/punctuation junk (e.g. "5 1", "4k", "1080p")
	letters := 0
	for _, r := range cleaned {
		if unicode.In(r, unicode.Han) || unicode.IsLetter(r) {
			letters++
		}
	}
	return letters == 0
}

// ExtractDirHints walks UP to 4 ancestor levels from dirPath (stopping at mount root / generic library bucket)
// so deeply nested Chinese cloud-drive folders like:
//   - `/yidong/我的视频/超人(2025)/tmdb-1061474` -> seriesHint="超人" (skips ID-only folder `tmdb-1061474`!)
//   - `/夸克/来自：分享/R 瑞克和莫D 1-8季.../第一季（2013）全11集.../4K 内封简英字幕 杜比环绕声-无损...`
//     -> skips quality-only leaf, captures Season 1 from `第一季（2013）...`, captures `瑞克和莫D` from grandparent!
//   - `/夸克/我的视频/唐顿庄园+六季合集+cXcY@FRDS/唐顿庄园S06.Downton.Abbey.2015...`
//     -> captures Season 6 + `唐顿庄园`!
func ExtractDirHints(dirPath string) (seriesHint string, seasonHint int, hasSeasonHint bool) {
	cleanDir := path.Clean("/" + strings.TrimSpace(dirPath))
	if cleanDir == "/" {
		return "", 0, false
	}
	parts := strings.Split(strings.Trim(cleanDir, "/"), "/")
	// Never treat mount root (parts[0], e.g. "yidong", "夸克") as a media title when there are deeper segments
	minIdx := 0
	if len(parts) > 1 {
		minIdx = 1
	}

	steps := 0
	for i := len(parts) - 1; i >= minIdx && steps < 4; i-- {
		seg := strings.TrimSpace(parts[i])
		if seg == "" {
			continue
		}
		steps++
		if IsGenericBucketDir(seg) {
			break
		}
		// Skip metadata-only ID folder (`tmdb-1061474`, `{tmdbid=1061474}`, `tt5950044`) — ID is extracted separately!
		if IsMetadataOnlyDir(seg) {
			continue
		}
		// Pure season folder (`S01`, `Season 02`, `第一季（2013）全11集 内封+内嵌字幕 4K+1080P`)
		if s, ok := ParseSeasonToken(seg); ok {
			if !hasSeasonHint {
				hasSeasonHint = true
				seasonHint = s
			}
			continue
		}
		// Glued `<SeriesName>S06.Downton.Abbey...` / `好想做一次S01` (never match multi-season packs like `S01~S09`!)
		if !seasonRangeRx.MatchString(seg) {
			if m := gluedSeasonDirRx.FindStringSubmatch(seg); len(m) == 4 {
				sNum := 0
				if m[2] != "" {
					sNum, _ = strconv.Atoi(m[2])
				} else if m[3] != "" {
					sNum = parseChineseNumber(m[3])
				}
				if sNum > 0 && !hasSeasonHint {
					hasSeasonHint = true
					seasonHint = sNum
				}
				if candTitle := CleanTitleFragment(m[1]); candTitle != "" && seriesHint == "" {
					seriesHint = candTitle
				}
				continue
			}
		}
		// Quality/subtitle/codec-only folder (`4K 内封简英字幕 杜比环绕声-无损（BluRay.x265...）`)
		if isQualityOnlyDir(seg) {
			continue
		}
		if seriesHint == "" {
			if cleaned := CleanTitleFragment(seg); cleaned != "" {
				seriesHint = cleaned
			}
		}
		if seriesHint != "" && (hasSeasonHint || steps >= 2) {
			break
		}
	}
	return seriesHint, seasonHint, hasSeasonHint
}

// ExtractDirYear walks up from dirPath to find the closest release year in ancestor folders
// (supports both half-width `(2025)` and full-width `（2025）`).
func ExtractDirYear(dirPath string) string {
	cleanDir := path.Clean("/" + strings.TrimSpace(dirPath))
	if cleanDir == "/" {
		return ""
	}
	parts := strings.Split(strings.Trim(cleanDir, "/"), "/")
	minIdx := 0
	if len(parts) > 1 {
		minIdx = 1
	}
	for i := len(parts) - 1; i >= minIdx && len(parts)-1-i < 4; i-- {
		seg := strings.TrimSpace(parts[i])
		if IsGenericBucketDir(seg) {
			break
		}
		if y := extractYear(seg); y != "" {
			return y
		}
	}
	return ""
}

)
var moviePartRx = regexp.MustCompile(`[（(](上|中|下|前篇|后篇|第[一二三四五六七八九十0-9]+部)[）)]`)

func movieReleaseAlias(raw string) (primary, alt string) {
	if len(raw) > 1024 || !containsCJK(raw) {
		return "", ""
	}
	m := movieAliasRx.FindStringSubmatch(raw)
	if m == nil || !containsCJK(m[1]) {
		return "", ""
	}
	// A tag such as 1080p or HDR alone isn't a title. Remove standard
	// release noise before accepting the parser's more specific boundaries.
	clean := CleanTitleFragment(m[2])
	if len(clean) < 3 {
		return "", ""
	}
	info, err := ptn.Parse(m[2])
	if err != nil || info == nil {
		return "", ""
	}
	alias := CleanTitleFragment(info.Title)
	if len(alias) < 3 || !(strings.EqualFold(clean, alias) || strings.HasPrefix(strings.ToLower(clean), strings.ToLower(alias)+" ")) {
		return "", ""
	}
	return CleanTitleFragment(m[1]), alias
}

func splitBilingualTitle(raw string) (primary, secondary string) {
	if strings.Contains(raw, " / ") {
		parts := strings.Split(raw, " / ")
		var cn, en string
		for _, p := range parts {
			c := strings.TrimSpace(p)
			if c == "" {
				continue
			}
			if containsCJK(c) && cn == "" {
				cn = c
			} else if en == "" {
				en = c
			}
		}
		if cn != "" {
			return cn, en
		}
		if en != "" {
			return en, ""
		}
	}
	return raw, ""
}

func CleanTitleFragment(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" || IsMetadataOnlyDir(s) || IsGenericBucketDir(s) {
		return ""
	}
	// Strip CRC32, website ads, explicit ID tags, @release signatures, file sizes, year ranges
	s = crc32BracketRx.ReplaceAllString(s, " ")
	s = websitePrefixRx.ReplaceAllString(s, " ")
	s = explicitIDTagRx.ReplaceAllString(s, " ")
	s = atReleaseSigRx.ReplaceAllString(s, " ")
	s = yearRangeRx.ReplaceAllString(s, " ")
	s = seasonRangeRx.ReplaceAllString(s, " ")
	s = fileSizeNoiseRx.ReplaceAllString(s, " ")
	// Keep year out of title cleanup if appended in parentheses (half-width or full-width!) or `-2021`
	s = stdMovieParenRx.ReplaceAllString(s, "$1")
	s = anyParenYearRx.ReplaceAllString(s, " ")
	s = trailingDashYrRx.ReplaceAllString(s, " ")
	s = releaseGroupRx.ReplaceAllString(s, " ")
	s = moviePartRx.ReplaceAllString(s, "$1")
	s = releaseNoiseRx.ReplaceAllString(s, " ")
	s = cnPackNoiseRx.ReplaceAllString(s, " ")
	s = strings.NewReplacer(".", " ", "_", " ", "+", " ").Replace(s)
	s = strings.Join(strings.Fields(s), " ")
	s = leadingCatalogRx.ReplaceAllString(s, "$1")
	s = strings.Trim(s, " -—·_.~|/+,，。：:")
	// Strip trailing region codes like `shameless us` -> `shameless` (only when multi-word ASCII)
	if !containsCJK(s) {
		s = trailingCountryRx.ReplaceAllString(s, "")
		s = strings.Trim(strings.TrimSpace(s), " -—·_.~|/+")
	}
	if s == "" {
		// Handle Chinese/Anime release folders & files where the show name itself is inside brackets:
		// e.g. `[好想做一次][全1-4季][英语中字][1080P蓝光][47G]` -> `好想做一次`
		// e.g. `[LoliHouse][葬送的芙莉莲 / Sousou no Frieren][01]` -> `葬送的芙莉莲`
		for _, m := range bracketGroupRx.FindAllStringSubmatch(raw, -1) {
			cand := strings.TrimSpace(m[1])
			if cand == "" {
				cand = strings.TrimSpace(m[2])
			}
			if cand == "" || bracketTagNoiseRx.MatchString(cand) {
				continue
			}
			if _, isNumErr := strconv.Atoi(cand); isNumErr == nil {
				continue
			}
			p, _ := splitBilingualTitle(cand)
			p = cnPackNoiseRx.ReplaceAllString(p, " ")
			p = strings.Join(strings.Fields(p), " ")
			p = strings.Trim(p, " -—·_.~|/+")
			if p != "" {
				return p
			}
		}
	}
	p, _ := splitBilingualTitle(s)
	return strings.Trim(strings.TrimSpace(p), " -—·_.~|/+,，")
}

func resolveTitleWithDirHint(fileRawTitle, seriesHint string) (primary, alt string) {
	p1, s1 := splitBilingualTitle(fileRawTitle)
	fileClean := CleanTitleFragment(p1)
	altClean := CleanTitleFragment(s1)
	dirClean := strings.TrimSpace(seriesHint)

	if fileClean == "" {
		return dirClean, altClean
	}
	if dirClean == "" {
		return fileClean, altClean
	}
	// Crucial real-world Chinese cloud-drive rule (e.g. `无耻之徒11季全/S01/shameless.us.s01e01.2160p.mp4`):
	// When parent folder has a clean Chinese title and filename has ASCII English title,
	// prefer Chinese title as primary and preserve English as AltTitle for TMDB verification!
	if containsCJK(dirClean) && !containsCJK(fileClean) {
		return dirClean, fileClean
	}
	if containsCJK(fileClean) && !containsCJK(dirClean) {
		if altClean == "" {
			altClean = dirClean
		}
		return fileClean, altClean
	}
	return fileClean, altClean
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
	if m := anyParenYearRx.FindStringSubmatch(raw); len(m) >= 2 {
		return m[1]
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
	if skipExtraRx.MatchString(stem) {
		return ParsedMedia{Skip: true, RuleID: "skip_extra_sample"}
	}
	seriesHint, seasonHint, hasSeasonHint := ExtractDirHints(dirPath)
	explicitIDs := scraper.ExtractExplicitIDs(dirPath + "/" + fileName)
	quality := extractQuality(stem)
	year := extractYear(stem)
	if year == "" {
		year = ExtractDirYear(dirPath)
	}

	// Collection wrapper protection (e.g. `/yidong/我的视频/x球大战合集/Star.Wars.1977.mkv`):
	// When multiple distinct movies live directly inside a `*合集` / `*系列` folder, DO NOT override
	// each movie's own filename with the collection folder's name!
	leafBase := path.Base(path.Clean("/" + strings.TrimSpace(dirPath)))
	movieDirHint := seriesHint
	if scopeKind == "movie" && IsCollectionWrapperDir(leafBase) {
		if fc := CleanTitleFragment(stem); fc != "" && len([]rune(fc)) >= 2 {
			movieDirHint = ""
		}
	}

	// Explicit movie mode or movie pattern without episode marker
	if scopeKind == "movie" {
		rawTitle := stem
		if m := stdMovieParenRx.FindStringSubmatch(stem); len(m) >= 3 {
			rawTitle = m[1]
			year = m[2]
		} else if m := stdMovieYearRx.FindStringSubmatch(stem); len(m) >= 3 {
			rawTitle = m[1]
			year = m[2]
		}
		title, alt := resolveTitleWithDirHint(rawTitle, movieDirHint)
		if cn, en := movieReleaseAlias(rawTitle); cn != "" && en != "" {
			title, alt = cn, en
		}
		if title == "" {
			title = stem
		}
		return ParsedMedia{
			MediaType:   "movie",
			SeriesName:  title,
			AltTitle:    alt,
			Year:        year,
			QualityTag:  quality,
			RuleID:      "standard_movie",
			ExplicitIDs: explicitIDs,
		}
	}

	// TV / Anime patterns (ported from MoviePilot metavideo.py + metaanime.py + openlist_scraper default_rules.json)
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
		endEp := 0
		if len(idx) >= 8 && idx[6] >= 0 && idx[7] > idx[6] {
			if e2, err := strconv.Atoi(stem[idx[6]:idx[7]]); err == nil && e2 > ep && e2-ep <= 4 {
				endEp = e2
			}
		}
		sPos := idx[2] - 1
		if sPos < 0 {
			sPos = 0
		}
		title, alt := resolveTitleWithDirHint(stem[:sPos], seriesHint)
		return ParsedMedia{MediaType: kind, SeriesName: title, AltTitle: alt, Season: s, Episode: ep, EndEpisode: endEp, Year: year, QualityTag: quality, RuleID: "standard_tv_s_e", ExplicitIDs: explicitIDs}
	}
	if m := stdTVXRx.FindStringSubmatch(stem); len(m) >= 4 {
		s, _ := strconv.Atoi(m[2])
		ep, _ := strconv.Atoi(m[3])
		title, alt := resolveTitleWithDirHint(m[1], seriesHint)
		return ParsedMedia{MediaType: kind, SeriesName: title, AltTitle: alt, Season: s, Episode: ep, Year: year, QualityTag: quality, RuleID: "standard_tv_x", ExplicitIDs: explicitIDs}
	}
	if m := specialEpRx.FindStringSubmatch(stem); len(m) >= 3 {
		ep, _ := strconv.Atoi(m[2])
		title, alt := resolveTitleWithDirHint(m[1], seriesHint)
		return ParsedMedia{MediaType: kind, SeriesName: title, AltTitle: alt, Season: 0, Episode: ep, Year: year, QualityTag: quality, RuleID: "special_ova_sp", ExplicitIDs: explicitIDs}
	}
	if m := cnEpisodeRx.FindStringSubmatch(stem); len(m) >= 3 {
		ep := parseChineseNumber(m[2])
		title, alt := resolveTitleWithDirHint(m[1], seriesHint)
		return ParsedMedia{MediaType: kind, SeriesName: title, AltTitle: alt, Season: defaultSeason, Episode: ep, Year: year, QualityTag: quality, RuleID: "cn_episode", ExplicitIDs: explicitIDs}
	}
	if m := animeBracketEpRx.FindStringSubmatch(stem); len(m) >= 3 {
		ep, _ := strconv.Atoi(m[2])
		title, alt := resolveTitleWithDirHint(m[1], seriesHint)
		return ParsedMedia{MediaType: kind, SeriesName: title, AltTitle: alt, Season: defaultSeason, Episode: ep, Year: year, QualityTag: quality, RuleID: "anime_double_brackets", ExplicitIDs: explicitIDs}
	}
	if m := animeFansubRx.FindStringSubmatch(stem); len(m) >= 3 {
		ep, _ := strconv.Atoi(m[2])
		title, alt := resolveTitleWithDirHint(m[1], seriesHint)
		return ParsedMedia{MediaType: kind, SeriesName: title, AltTitle: alt, Season: defaultSeason, Episode: ep, Year: year, QualityTag: quality, RuleID: "anime_fansub_brackets", ExplicitIDs: explicitIDs}
	}
	if m := simpleDashEpRx.FindStringSubmatch(stem); len(m) >= 3 {
		ep, _ := strconv.Atoi(m[2])
		title, alt := resolveTitleWithDirHint(m[1], seriesHint)
		return ParsedMedia{MediaType: kind, SeriesName: title, AltTitle: alt, Season: defaultSeason, Episode: ep, Year: year, QualityTag: quality, RuleID: "simple_dash_episode", ExplicitIDs: explicitIDs}
	}
	if m := epOnlyRx.FindStringSubmatch(stem); len(m) >= 3 {
		ep, _ := strconv.Atoi(m[2])
		title, alt := resolveTitleWithDirHint(m[1], seriesHint)
		return ParsedMedia{MediaType: kind, SeriesName: title, AltTitle: alt, Season: defaultSeason, Episode: ep, Year: year, QualityTag: quality, RuleID: "ep_prefix", ExplicitIDs: explicitIDs}
	}
	if m := bareNumberEpRx.FindStringSubmatch(strings.TrimSpace(stem)); len(m) == 2 && seriesHint != "" {
		ep, _ := strconv.Atoi(m[1])
		return ParsedMedia{MediaType: kind, SeriesName: seriesHint, Season: defaultSeason, Episode: ep, Year: year, QualityTag: quality, RuleID: "bare_number_dir_hint", ExplicitIDs: explicitIDs}
	}

	// Fallback: if dirPath is a movie-like folder and no episode number detected
	title, alt := resolveTitleWithDirHint(stem, movieDirHint)
	return ParsedMedia{MediaType: "movie", SeriesName: title, AltTitle: alt, Year: year, QualityTag: quality, RuleID: "fallback_movie", ExplicitIDs: explicitIDs}
}

// FormatStandardName generates Emby / Jellyfin / Infuse / Kodi standard filenames (adapted from MoviePilot & openlist_scraper).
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
	if parsed.EndEpisode > parsed.Episode {
		return fmt.Sprintf("%s - S%02dE"+epFmt+"-E"+epFmt+"%s", title, parsed.Season, parsed.Episode, parsed.EndEpisode, ext)
	}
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

// ReadFile downloads a small cloud text/metadata file (e.g. tvshow.nfo / <stem>.nfo) from OpenList
// using /api/fs/get -> raw_url with /p/ proxy fallback so other devices can hydrate without TMDB calls!
func (c *OpenListClient) ReadFile(ctx context.Context, remotePath string, maxBytes int64) ([]byte, error) {
	if maxBytes <= 0 {
		maxBytes = 512 * 1024
	}
	norm := path.Clean("/" + strings.TrimSpace(remotePath))
	payload, _ := json.Marshal(map[string]any{"path": norm, "password": ""})
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.BaseURL+"/api/fs/get", bytes.NewReader(payload))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	if c.Token != "" {
		req.Header.Set("Authorization", c.Token)
	}
	var targetURLs []string
	if resp, err := c.HTTP.Do(req); err == nil {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 512*1024))
		resp.Body.Close()
		var parsed struct {
			Code int `json:"code"`
			Data struct {
				RawURL string `json:"raw_url"`
				Sign   string `json:"sign"`
			} `json:"data"`
		}
		if json.Unmarshal(body, &parsed) == nil && parsed.Code == 200 {
			if strings.TrimSpace(parsed.Data.RawURL) != "" {
				targetURLs = append(targetURLs, strings.TrimSpace(parsed.Data.RawURL))
			}
			segs := strings.Split(strings.TrimPrefix(norm, "/"), "/")
			for i, seg := range segs {
				segs[i] = url.PathEscape(seg)
			}
			pURL := c.BaseURL + "/p/" + strings.Join(segs, "/") + "?force=1&d=1"
			if parsed.Data.Sign != "" {
				pURL += "&sign=" + url.QueryEscape(parsed.Data.Sign)
			}
			targetURLs = append(targetURLs, pURL)
		}
	}
	if len(targetURLs) == 0 {
		segs := strings.Split(strings.TrimPrefix(norm, "/"), "/")
		for i, seg := range segs {
			segs[i] = url.PathEscape(seg)
		}
		targetURLs = append(targetURLs, c.BaseURL+"/p/"+strings.Join(segs, "/")+"?force=1&d=1")
	}

	var lastErr error
	for _, u := range targetURLs {
		greq, err := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
		if err != nil {
			lastErr = err
			continue
		}
		if c.Token != "" && strings.HasPrefix(u, c.BaseURL) {
			greq.Header.Set("Authorization", c.Token)
		}
		gresp, err := c.HTTP.Do(greq)
		if err != nil {
			lastErr = err
			continue
		}
		if gresp.StatusCode >= 200 && gresp.StatusCode < 300 {
			data, rErr := io.ReadAll(io.LimitReader(gresp.Body, maxBytes))
			gresp.Body.Close()
			if rErr == nil && len(data) > 0 {
				return data, nil
			}
			lastErr = rErr
			continue
		}
		gresp.Body.Close()
		lastErr = fmt.Errorf("HTTP %d", gresp.StatusCode)
	}
	if lastErr == nil {
		lastErr = fmt.Errorf("empty response")
	}
	return nil, lastErr
}

type canonicalCacheEntry struct {
	Title  string
	Year   string
	TmdbID int
}

type dirConsensus struct {
	titles    map[string]int
	titleMeta map[string]canonicalCacheEntry
	mediaType string
	seasons   map[int]bool
	videoCnt  int
}

func pathDepth(p string) int {
	clean := strings.Trim(path.Clean("/"+strings.TrimSpace(p)), "/")
	if clean == "" {
		return 0
	}
	return len(strings.Split(clean, "/"))
}

// PlanDirectoryRenames walks up to 200 subdirectories (depth 5) under rootDir, parses every movie/TV/anime file
// using MoviePilot + openlist_scraper rules, resolves canonical titles via explicit IDs (`tmdb-1061474`) +
// fuzzy-scored TMDB/Douban/IMDb/Bangumi SmartMatch, pairs sibling subtitles/NFO/posters, AND plans standardized
// source-folder & season-folder renames (bottom-up, never touching mount roots or multi-title library buckets!).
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
	dirStats := map[string]*dirConsensus{}
	dirSiblings := map[string]map[string]bool{}
	onlineTimeouts := 0
	var plan []RenamePlanItem

	recordDirConsensus := func(dir, title, year, mediaType string, tmdbID, season int) {
		cur := path.Clean("/" + strings.TrimSpace(dir))
		for cur != "/" && cur != "." {
			if cur != cleanRoot && !strings.HasPrefix(cur, cleanRoot+"/") {
				break
			}
			ds, ok := dirStats[cur]
			if !ok {
				ds = &dirConsensus{
					titles:    map[string]int{},
					titleMeta: map[string]canonicalCacheEntry{},
					mediaType: mediaType,
					seasons:   map[int]bool{},
				}
				dirStats[cur] = ds
			}
			key := strings.ToLower(strings.TrimSpace(title))
			if key != "" {
				ds.titles[key]++
				prev := ds.titleMeta[key]
				if prev.Title == "" {
					prev.Title = title
				}
				if prev.Year == "" && year != "" {
					prev.Year = year
				}
				if prev.TmdbID == 0 && tmdbID > 0 {
					prev.TmdbID = tmdbID
				}
				ds.titleMeta[key] = prev
			}
			if season > 0 {
				ds.seasons[season] = true
			}
			ds.videoCnt++
			if cur == cleanRoot {
				break
			}
			cur = path.Dir(cur)
		}
	}

	for len(queue) > 0 && visited < 200 {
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

		sibSet := map[string]bool{}
		var videos []OpenListEntry
		fileSet := map[string]bool{}
		for _, e := range entries {
			sibSet[strings.ToLower(e.Name)] = true
			if e.IsDir {
				if cur.depth < 5 && !strings.HasPrefix(e.Name, ".") && !strings.HasPrefix(e.Name, "@") {
					queue = append(queue, dirTask{path: path.Join(cur.path, e.Name), depth: cur.depth + 1})
				}
			} else {
				fileSet[e.Name] = true
				if IsVideoFile(e.Name) {
					videos = append(videos, e)
				}
			}
		}
		dirSiblings[cur.path] = sibSet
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
			canonTmdbID := p.ExplicitIDs.TmdbID
			if resolveOnline && sc != nil && onlineTimeouts < 2 {
				cacheKey := strings.ToLower(fmt.Sprintf("%s|%s|%s|%s|%d|%d|%d|%s",
					p.MediaType, p.SeriesName, p.AltTitle, p.Year,
					p.ExplicitIDs.TmdbID, p.ExplicitIDs.BangumiID, p.ExplicitIDs.DoubanID, p.ExplicitIDs.ImdbID))
				if cached, ok := canonicalCache[cacheKey]; ok {
					canonTitle, canonYear, canonTmdbID = cached.Title, cached.Year, cached.TmdbID
				} else {
					var yrPtr *int
					if y, err := strconv.Atoi(p.Year); err == nil && y > 1900 {
						yrPtr = &y
					}
					lookupCtx, cancelLookup := context.WithTimeout(ctx, 8*time.Second)
					startLookup := time.Now()
					best, _ := sc.SmartMatch(lookupCtx, p.MediaType, p.SeriesName, p.AltTitle, yrPtr, p.ExplicitIDs)
					cancelLookup()
					if best != nil && strings.TrimSpace(best.Title) != "" {
						canonTitle = best.Title
						if best.Year != nil && *best.Year > 0 {
							canonYear = strconv.Itoa(*best.Year)
						}
						if best.Source == "tmdb" && best.ExternalID > 0 {
							canonTmdbID = best.ExternalID
						}
						onlineTimeouts = 0
					} else if time.Since(startLookup) >= 7*time.Second {
						onlineTimeouts++
					}
					canonicalCache[cacheKey] = canonicalCacheEntry{Title: canonTitle, Year: canonYear, TmdbID: canonTmdbID}
				}
			}

			recordDirConsensus(cur.path, canonTitle, canonYear, p.MediaType, canonTmdbID, p.Season)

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
				IsDir:          false,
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
					IsDir:          false,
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

	// Stage 2: Plan standardized source-folder & season-folder renames (deepest-first safe order!).
	// Examples:
	//   - `/yidong/我的视频/超人（2025）` -> `/yidong/我的视频/超人 (2025)`
	//   - `/yidong/我的视频/美剧.V世代.1-2季，第2季更新` -> `/yidong/我的视频/V世代 (2023)`
	//   - `/夸克/我的视频/唐顿庄园+六季合集+cXcY@FRDS/唐顿庄园S06.Downton.Abbey.2015...` -> `唐顿庄园 (2010)/Season 06`
	//   - `/夸克/来自：分享/R 瑞克和莫D 1-8季.../第一季（2013）全11集...` -> `瑞克和莫蒂 (2013)/Season 01`
	// NEVER renames mount roots (`/yidong`), generic buckets (`我的视频`), or multi-title folders (`x球大战合集`)!
	var candidateDirs []string
	for d := range dirStats {
		candidateDirs = append(candidateDirs, d)
	}
	sort.Slice(candidateDirs, func(i, j int) bool {
		di, dj := pathDepth(candidateDirs[i]), pathDepth(candidateDirs[j])
		if di != dj {
			return di > dj // deepest first!
		}
		return candidateDirs[i] < candidateDirs[j]
	})

	for _, dirPath := range candidateDirs {
		if pathDepth(dirPath) < 2 {
			continue // Never rename `/` or mount roots like `/yidong` or `/夸克`!
		}
		base := path.Base(dirPath)
		parent := path.Dir(dirPath)
		if IsGenericBucketDir(base) || isQualityOnlyDir(base) {
			continue
		}
		ds := dirStats[dirPath]
		// Only rename a folder when ALL videos inside it belong to ONE single canonical title!
		if ds == nil || len(ds.titles) != 1 || ds.videoCnt == 0 {
			continue
		}
		var meta canonicalCacheEntry
		for _, m := range ds.titleMeta {
			meta = m
		}
		if SanitizeFilename(meta.Title) == "" {
			continue
		}

		var targetDirName string
		// Case A: Explicit metadata-only subfolder like `超人(2025)/tmdb-1061474` -> keep clean ID tag `超人 (2025) {tmdb-1061474}`
		// ONLY leave untouched if parent is already the movie folder, OR normalize parent to `超人 (2025)` and keep `tmdb-1061474` intact?
		// Better: if it's a pure `tmdb-1061474` folder under `超人(2025)`, preserve the ID while cleaning its name!
		if IsMetadataOnlyDir(base) {
			continue // Preserve `tmdb-1061474` metadata folder intact; its parent `超人(2025)` gets cleanly renamed to `超人 (2025)`!
		}

		// Case B: Season folder inside a TV/Anime show (`S01`, `第一季（2013）全11集...`, `唐顿庄园S06.Downton.Abbey...`)
		// Multi-season pack folders like `美剧.老爸老妈烂漫史 .S01~S09` are show root folders, NOT single-season folders!
		isSeasonFolder := false
		seasonNum := 0
		if s, ok := ParseSeasonToken(base); ok {
			isSeasonFolder = true
			seasonNum = s
		} else if !seasonRangeRx.MatchString(base) {
			if m := gluedSeasonDirRx.FindStringSubmatch(base); len(m) == 4 {
				if m[2] != "" {
					seasonNum, _ = strconv.Atoi(m[2])
				} else if m[3] != "" {
					seasonNum = parseChineseNumber(m[3])
				}
				if seasonNum > 0 {
					isSeasonFolder = true
				}
			}
		}

		if isSeasonFolder && ds.mediaType != "movie" {
			if seasonNum == 0 {
				targetDirName = "Specials"
			} else {
				targetDirName = fmt.Sprintf("Season %02d", seasonNum)
			}
		} else {
			// Case C: Movie or TV/Anime source folder (`超人（2025）`, `美剧.V世代.1-2季，第2季更新`, `R 瑞克和莫D 1-8季...`)
			// Skip if parent folder ALSO represents the exact same single movie/show (avoid renaming nested subfolder redundantly)
			if parentDS, ok := dirStats[parent]; ok && len(parentDS.titles) == 1 && pathDepth(parent) >= 2 && !IsGenericBucketDir(path.Base(parent)) {
				if _, same := parentDS.titles[strings.ToLower(strings.TrimSpace(meta.Title))]; same {
					continue
				}
			}
			cleanTitle := SanitizeFilename(meta.Title)
			if meta.Year != "" {
				targetDirName = fmt.Sprintf("%s (%s)", cleanTitle, meta.Year)
			} else {
				targetDirName = cleanTitle
			}
		}

		if targetDirName == "" || targetDirName == base {
			continue
		}
		// Prevent collision with existing sibling in parent directory
		if parentSibs, ok := dirSiblings[parent]; ok && parentSibs[strings.ToLower(targetDirName)] {
			continue
		}
		if dirSiblings[parent] == nil {
			dirSiblings[parent] = map[string]bool{}
		}
		dirSiblings[parent][strings.ToLower(targetDirName)] = true

		plan = append(plan, RenamePlanItem{
			DirPath:        parent,
			OldPath:        dirPath,
			NewPath:        path.Join(parent, targetDirName),
			SrcName:        base,
			NewName:        targetDirName,
			IsDir:          true,
			IsSidecar:      false,
			MediaType:      ds.mediaType,
			CanonicalTitle: meta.Title,
			Year:           meta.Year,
			Season:         seasonNum,
		})
	}

	return plan, nil
}

func ApplyPlan(ctx context.Context, client *OpenListClient, items []RenamePlanItem) ApplyResult {
	byDir := map[string][][2]string{}
	var dirOrder []string
	var folderItems []RenamePlanItem

	for _, it := range items {
		if it.SrcName == "" || it.NewName == "" || it.SrcName == it.NewName {
			continue
		}
		if it.IsDir {
			folderItems = append(folderItems, it)
			continue
		}
		if _, ok := byDir[it.DirPath]; !ok {
			dirOrder = append(dirOrder, it.DirPath)
		}
		byDir[it.DirPath] = append(byDir[it.DirPath], [2]string{it.SrcName, it.NewName})
	}

	// Step 1: Rename files FIRST while their current directory paths are still valid!
	sort.Strings(dirOrder)
	var out ApplyResult
	for _, dir := range dirOrder {
		pairs := byDir[dir]
		okCount, errs := client.BatchRename(ctx, dir, pairs)
		out.Renamed += okCount
		out.Failed += len(pairs) - okCount
		out.Errors = append(out.Errors, errs...)
	}

	// Step 2: Rename folders BOTTOM-UP (deepest path first: Season folder BEFORE parent show folder!)
	sort.Slice(folderItems, func(i, j int) bool {
		di, dj := pathDepth(folderItems[i].OldPath), pathDepth(folderItems[j].OldPath)
		if di != dj {
			return di > dj
		}
		return folderItems[i].OldPath > folderItems[j].OldPath
	})
	for _, fi := range folderItems {
		if err := client.RenameOne(ctx, fi.OldPath, fi.NewName); err == nil {
			out.Renamed++
			out.RenamedDirs = append(out.RenamedDirs, [2]string{fi.OldPath, fi.NewPath})
		} else {
			out.Failed++
			out.Errors = append(out.Errors, fmt.Sprintf("[dir] %s -> %s: %v", fi.SrcName, fi.NewName, err))
		}
	}
	return out
}
