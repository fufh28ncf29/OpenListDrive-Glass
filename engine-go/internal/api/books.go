package api

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	_ "embed"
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
)

//go:embed books.html
var bookPage []byte

func (s *Server) authorizedBooks(path, token string) bool {
	if path != "/v1/book-library" && path != "/v1/book-fetch" {
		return false
	}
	hash := sha256.Sum256([]byte("glass-books:" + s.Token))
	return subtle.ConstantTimeCompare([]byte(token), []byte(hex.EncodeToString(hash[:]))) == 1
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
		MaxIdleConns: 4, IdleConnTimeout: time.Minute,
		DialContext: func(ctx context.Context, network, address string) (net.Conn, error) {
			host, port, err := net.SplitHostPort(address)
			if err != nil { return nil, err }
			ips, err := net.DefaultResolver.LookupNetIP(ctx, "ip", host)
			if err != nil { return nil, err }
			for _, ip := range ips {
				if publicBookIP(ip) {
					dial := net.Dialer{Timeout: 5*time.Second}
					conn, err := dial.DialContext(ctx, "tcp", net.JoinHostPort(ip.String(),port))
					if err == nil { return conn, nil }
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

func (s *Server) registerBooks() {
	s.mux.HandleFunc("/v1/book-ui", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Header().Set("Referrer-Policy", "no-referrer")
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Content-Security-Policy", "default-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'; connect-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'")
		_, _ = w.Write(bookPage)
	})
	s.mux.HandleFunc("/v1/book-library", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		var data []byte
		switch r.Method {
		case "POST":
			var err error
			data, err = io.ReadAll(http.MaxBytesReader(w, r.Body, 4<<20))
			if err != nil || !json.Valid(data) || len(data)==0 || data[0]!='{' {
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
		var q struct { URL string }
		if r.Method != "POST" || json.NewDecoder(http.MaxBytesReader(w, r.Body, 16384)).Decode(&q) != nil {
			w.WriteHeader(400)
			return
		}
		req, err := http.NewRequestWithContext(r.Context(), "GET", q.URL, nil)
		if err != nil || !bookURL(req.URL) {
			w.WriteHeader(400)
			return
		}
		resp, err := bookHTTP.Do(req)
		if err != nil {
			w.WriteHeader(502)
			return
		}
		defer resp.Body.Close()
		if resp.StatusCode != 200 {
			w.WriteHeader(502)
			return
		}
		data, err := io.ReadAll(http.MaxBytesReader(w, resp.Body, 4<<20))
		if err != nil {
			w.WriteHeader(413)
			return
		}
		w.Header().Set("Cache-Control", "no-store")
		_ = json.NewEncoder(w).Encode(map[string]string{"url": resp.Request.URL.String(), "text": string(data)})
	})
}
