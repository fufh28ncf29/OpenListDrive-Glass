package api

import (
	"crypto/sha256"
	"fmt"
	"net/http/httptest"
	"net/netip"
	"path/filepath"
	"strings"
	"testing"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
)

func TestBookAccess(t *testing.T) {
	for _, ip := range []string{"127.0.0.1","::1","::ffff:127.0.0.1","169.254.169.254","10.0.0.2","100.96.0.3","fd00::1","2002:7f00:1::"} {
		if publicBookIP(netip.MustParseAddr(ip)) { t.Fatal(ip) }
	}
	store, err := db.Open(filepath.Join(t.TempDir(), "books.db"))
	if err != nil { t.Fatal(err) }
	defer store.Close()
	s := New(store,"secret")
	key := fmt.Sprintf("%x",sha256.Sum256([]byte("glass-books:secret")))
	check := func(method, path, auth, body string, status int) string {
		t.Helper()
		req := httptest.NewRequest(method,path,strings.NewReader(body))
		req.Header.Set("Authorization","Bearer "+auth)
		w := httptest.NewRecorder()
		s.authMiddleware(s.mux).ServeHTTP(w,req)
		if w.Code != status { t.Fatalf("%s: got %d, expected %d", path,w.Code,status) }
		return w.Body.String()
	}
	check("GET","/v1/book-ui","","",200)
	check("GET","/v1/book-library","","",401)
	check("GET","/v1/books/items",key,"",401)
	check("POST","/v1/book-fetch",key,`{"url":"file:///tmp/test"}`,400)
	check("POST","/v1/book-fetch",key,`{"url":"http://127.0.0.1/"}`,502)
	const data = `{"sources":[],"last":{"index":4}}`
	check("POST","/v1/book-library",key,data,200)
	if check("GET","/v1/book-library",key,"",200) != data { t.Fatal("wrong library") }
	check("POST","/v1/book-fetch",key,`{"url":"https://books.example/s","method":"DELETE"}`,400)
	if !allowedBookHeader("Referer") || allowedBookHeader("Cookie") || allowedBookHeader("Authorization") {
		t.Fatal("book header allowlist violation")
	}
	if got := detectBookCharset("text/html; charset=gbk", []byte("hi")); got != "gb18030" {
		t.Fatalf("expected gb18030, got %s", got)
	}
	if got := detectBookCharset("text/html", []byte(`<meta charset="gb2312">`)); got != "gb18030" {
		t.Fatalf("expected meta gb18030, got %s", got)
	}
	if got := detectBookCharset("text/html", []byte("正常UTF-8正文")); got != "utf-8" {
		t.Fatalf("expected utf-8, got %s", got)
	}
}
