package api

import (
	"encoding/json"
	"fmt"
	"net/http"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
)

// Immich-inspired unified chronological time-bucket & "On This Day" Memories API.
// Mirrors immich-app/immich `/api/timeline/buckets` & `/api/memories` concepts so
// Windows, macOS, iOS, and Android share ONE authoritative bucketed photo timeline.

type PhotoTimeBucket struct {
	Key        string   `json:"key"`
	Label      string   `json:"label"`
	Count      int      `json:"count"`
	FirstPath  string   `json:"first_path"`
	CoverPaths []string `json:"cover_paths,omitempty"`
}

type PhotoMemoryLane struct {
	Title      string           `json:"title"`
	Year       int              `json:"year"`
	Count      int              `json:"count"`
	CoverPath  string           `json:"cover_path"`
	SampleList []db.IndexedFile `json:"items"`
}

var photoMediaExts = []string{
	"jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "bmp", "avif", "dng", "cr2", "nef", "arw",
	"mp4", "mov", "m4v", "mkv", "webm",
}

func formatBucket(ts time.Time, granularity string) (key, label string) {
	if ts.Unix() <= 0 {
		return "unknown", "未知日期"
	}
	local := ts.Local()
	weekdays := [...]string{"周日", "周一", "周二", "周三", "周四", "周五", "周六"}
	switch strings.ToLower(granularity) {
	case "year":
		return local.Format("2006"), fmt.Sprintf("%d年", local.Year())
	case "month":
		return local.Format("2006-01"), fmt.Sprintf("%d年%d月", local.Year(), int(local.Month()))
	default:
		return local.Format("2006-01-02"), fmt.Sprintf("%d年%d月%d日 · %s", local.Year(), int(local.Month()), local.Day(), weekdays[local.Weekday()])
	}
}

func (s *Server) registerPhotos() {
	s.mux.HandleFunc("/v1/photos/buckets", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		siteID := q.Get("site_id")
		prefix := q.Get("prefix")
		gran := q.Get("granularity")
		if gran == "" {
			gran = "day"
		}

		// Iterate all pages via keyset cursor — zero silent truncation!
		var all []db.IndexedFile
		cursor := ""
		for {
			page, err := s.Store.QueryIndexedPaged(r.Context(), siteID, prefix, photoMediaExts, cursor, 500)
			if err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			all = append(all, page.Items...)
			if !page.HasMore || page.NextCursor == "" {
				break
			}
			cursor = page.NextCursor
		}

		sort.SliceStable(all, func(i, j int) bool {
			return all[i].ModifiedUnix > all[j].ModifiedUnix
		})

		bucketMap := map[string]*PhotoTimeBucket{}
		var order []string
		for _, f := range all {
			ts := time.Unix(f.ModifiedUnix, 0)
			key, label := formatBucket(ts, gran)
			b, ok := bucketMap[key]
			if !ok {
				b = &PhotoTimeBucket{Key: key, Label: label, FirstPath: f.RemotePath}
				bucketMap[key] = b
				order = append(order, key)
			}
			b.Count++
			if len(b.CoverPaths) < 4 {
				b.CoverPaths = append(b.CoverPaths, f.RemotePath)
			}
		}

		buckets := make([]PhotoTimeBucket, 0, len(order))
		for _, k := range order {
			buckets = append(buckets, *bucketMap[k])
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"granularity": gran,
			"total_items": len(all),
			"buckets":     buckets,
		})
	})

	s.mux.HandleFunc("/v1/photos/memories", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		siteID := q.Get("site_id")
		prefix := q.Get("prefix")
		now := time.Now()
		targetMonth := int(now.Month())
		targetDay := now.Day()
		if m, err := strconv.Atoi(q.Get("month")); err == nil && m >= 1 && m <= 12 {
			targetMonth = m
		}
		if d, err := strconv.Atoi(q.Get("day")); err == nil && d >= 1 && d <= 31 {
			targetDay = d
		}

		var all []db.IndexedFile
		cursor := ""
		for {
			page, err := s.Store.QueryIndexedPaged(r.Context(), siteID, prefix, photoMediaExts, cursor, 500)
			if err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			all = append(all, page.Items...)
			if !page.HasMore || page.NextCursor == "" {
				break
			}
			cursor = page.NextCursor
		}

		byYear := map[int][]db.IndexedFile{}
		for _, f := range all {
			if f.ModifiedUnix <= 0 {
				continue
			}
			lt := time.Unix(f.ModifiedUnix, 0).Local()
			if int(lt.Month()) == targetMonth && lt.Day() == targetDay && lt.Year() < now.Year() {
				byYear[lt.Year()] = append(byYear[lt.Year()], f)
			}
		}

		var years []int
		for y := range byYear {
			years = append(years, y)
		}
		sort.Sort(sort.Reverse(sort.IntSlice(years)))

		var lanes []PhotoMemoryLane
		for _, y := range years {
			items := byYear[y]
			sample := items
			if len(sample) > 40 {
				sample = sample[:40]
			}
			lanes = append(lanes, PhotoMemoryLane{
				Title:      fmt.Sprintf("%d 年今日", y),
				Year:       y,
				Count:      len(items),
				CoverPath:  items[0].RemotePath,
				SampleList: sample,
			})
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"memories": lanes,
		})
	})
}
