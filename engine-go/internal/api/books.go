package api

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	_ "embed"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strings"
	"time"
	"unicode/utf8"
)

//go:embed books.html
var bookPage []byte

func (s *Server) booksKey() string {
	hash := sha256.Sum256([]byte("glass-books:" + s.Token))
	return hex.EncodeToString(hash[:])
}

func (s *Server) authorizedBooks(reqPath, token string) bool {
	switch reqPath {
	case "/v1/book-library",
		"/v1/book-fetch",
		"/v1/books/feed",
		"/v1/books/openlist/ls",
		"/v1/books/sync-scope",
		"/v1/books/favorite",
		"/v1/books/progress",
		"/v1/books/cover":
		return subtle.ConstantTimeCompare([]byte(token), []byte(s.booksKey())) == 1
	default:
		return false
	}
}

func (s *Server) booksAssetAuthorized(r *http.Request) bool {
	if s.Token == "" {
		return true
	}
	k := strings.TrimSpace(r.URL.Query().Get("k"))
	if k != "" && subtle.ConstantTimeCompare([]byte(k), []byte(s.booksKey())) == 1 {
		return true
	}
	got := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
	if got == s.Token || subtle.ConstantTimeCompare([]byte(got), []byte(s.booksKey())) == 1 {
		return true
	}
	return false
}

// Validate every dial, including redirects. Never pass credentials, cookies or
// a user-defined proxy to a source, and never resolve the host a second time.
func publicBookIP(ip netip.Addr) bool {
	ip = ip.Unmap()
	if !ip.IsGlobalUnicast() || ip.IsPrivate() || ip.Zone() != "" {
		return false
	}
	if ip.Is6() && !netip.MustParsePrefix("2000::/3").Contains(ip) {
		return false
	}
	for _, block := range []string{"100.64.0.0/10", "192.0.0.0/24", "192.0.2.0/24", "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24", "2001::/23", "2001:db8::/32", "2002::/16"} {
		if netip.MustParsePrefix(block).Contains(ip) {
			return false
		}
	}
	return true
}

var bookHTTP = &http.Client{
	Timeout: 16 * time.Second,
	Transport: &http.Transport{
		MaxResponseHeaderBytes: 65536,
		MaxIdleConns:           4,
		IdleConnTimeout:        time.Minute,
		DialContext: func(ctx context.Context, network, address string) (net.Conn, error) {
			host, port, err := net.SplitHostPort(address)
			if err != nil {
				return nil, err
			}
			ips, err := net.DefaultResolver.LookupNetIP(ctx, "ip", host)
			if err != nil {
				return nil, err
			}
			for _, ip := range ips {
				if publicBookIP(ip) {
					dial := net.Dialer{Timeout: 5 * time.Second}
					conn, err := dial.DialContext(ctx, "tcp", net.JoinHostPort(ip.String(), port))
					if err == nil {
						return conn, nil
					}
				}
			}
			return nil, errors.New("no reachable public address")
		},
	},
	CheckRedirect: func(req *http.Request, via []*http.Request) error {
		if len(via) > 4 || !bookURL(req.URL) || !strings.EqualFold(via[0].URL.Hostname(), req.URL.Hostname()) || (via[len(via)-1].URL.Scheme == "https" && req.URL.Scheme != "https") {
			return errors.New("disallowed redirect")
		}
		return nil
	},
}

func bookURL(u *url.URL) bool {
	return u != nil && u.Hostname() != "" && u.User == nil &&
		((u.Scheme == "https" && (u.Port() == "" || u.Port() == "443")) ||
			(u.Scheme == "http" && (u.Port() == "" || u.Port() == "80")))
}

func allowedBookHeader(key string) bool {
	switch strings.ToLower(strings.TrimSpace(key)) {
	case "user-agent", "accept", "accept-language", "referer", "content-type", "x-requested-with":
		return true
	default:
		return false
	}
}

func detectBookCharset(contentType string, raw []byte) string {
	lowerCT := strings.ToLower(contentType)
	for _, cs := range []string{"gb18030", "gbk", "gb2312", "big5", "utf-8"} {
		if strings.Contains(lowerCT, cs) {
			if cs == "gb2312" || cs == "gbk" {
				return "gb18030"
			}
			return cs
		}
	}
	headLen := len(raw)
	if headLen > 2048 {
		headLen = 2048
	}
	head := strings.ToLower(string(raw[:headLen]))
	if strings.Contains(head, "charset=gb") || strings.Contains(head, `charset="gb`) {
		return "gb18030"
	}
	if strings.Contains(head, "charset=big5") || strings.Contains(head, `charset="big5`) {
		return "big5"
	}
	if !utf8.Valid(raw) {
		return "gb18030"
	}
	return "utf-8"
}

func (s *Server) registerBooks() {
	s.mux.HandleFunc("/v1/book-ui", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Header().Set("Referrer-Policy", "no-referrer")
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Content-Security-Policy", "default-src 'none'; frame-ancestors 'self'; base-uri 'none'; form-action 'none'; connect-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'")
		_, _ = w.Write(bookPage)
	})
	s.mux.HandleFunc("/v1/book-library", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		var data []byte
		switch r.Method {
		case "POST":
			var err error
			data, err = io.ReadAll(http.MaxBytesReader(w, r.Body, 8<<20))
			if err != nil || !json.Valid(data) || len(data) == 0 || data[0] != '{' {
				http.Error(w, "invalid library", 400)
				return
			}
		case "GET":
		default:
			w.WriteHeader(405)
			return
		}
		data, err := s.Store.BookLibrary(r.Context(), data)
		if err != nil {
			http.Error(w, "library unavailable", 500)
			return
		}
		_, _ = w.Write(data)
	})
	s.mux.HandleFunc("/v1/book-fetch", func(w http.ResponseWriter, r *http.Request) {
		var q struct {
			URL     string            `json:"url"`
			Method  string            `json:"method"`
			Body    string            `json:"body"`
			Headers map[string]string `json:"headers"`
			Charset string            `json:"charset"`
		}
		if r.Method != "POST" || json.NewDecoder(http.MaxBytesReader(w, r.Body, 32768)).Decode(&q) != nil {
			w.WriteHeader(400)
			return
		}
		method := strings.ToUpper(strings.TrimSpace(q.Method))
		if method == "" {
			method = http.MethodGet
		}
		if method != http.MethodGet && method != http.MethodPost {
			w.WriteHeader(400)
			return
		}
		var bodyReader io.Reader
		if method == http.MethodPost {
			bodyReader = strings.NewReader(q.Body)
		}
		req, err := http.NewRequestWithContext(r.Context(), method, q.URL, bodyReader)
		if err != nil || !bookURL(req.URL) {
			w.WriteHeader(400)
			return
		}
		req.Header.Set("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")
		if method == http.MethodPost {
			req.Header.Set("Content-Type", "application/x-www-form-urlencoded; charset=utf-8")
		}
		for k, v := range q.Headers {
			if allowedBookHeader(k) && len(v) <= 512 && !strings.ContainsAny(v, "\r\n") {
				req.Header.Set(k, v)
			}
		}
		resp, err := bookHTTP.Do(req)
		if err != nil {
			w.WriteHeader(502)
			return
		}
		defer resp.Body.Close()
		if resp.StatusCode < 200 || resp.StatusCode >= 300 {
			w.WriteHeader(502)
			return
		}
		data, err := io.ReadAll(http.MaxBytesReader(w, resp.Body, 4<<20))
		if err != nil {
			w.WriteHeader(413)
			return
		}
		cs := strings.ToLower(strings.TrimSpace(q.Charset))
		if cs == "" {
			cs = detectBookCharset(resp.Header.Get("Content-Type"), data)
		} else if cs == "gbk" || cs == "gb2312" {
			cs = "gb18030"
		}
		out := map[string]string{
			"url":     resp.Request.URL.String(),
			"charset": cs,
		}
		if cs == "utf-8" && utf8.Valid(data) {
			out["text"] = string(data)
		} else {
			out["b64"] = base64.StdEncoding.EncodeToString(data)
			out["text"] = string(data)
		}
		w.Header().Set("Cache-Control", "no-store")
		_ = json.NewEncoder(w).Encode(out)
	})
}
