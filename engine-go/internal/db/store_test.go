package db

import (
	"context"
	"fmt"
	"path/filepath"
	"testing"
)

func TestQueryIndexedByExtensionsAndHighlights(t *testing.T) {
	ctx := context.Background()
	st, err := Open(filepath.Join(t.TempDir(), "metadata.db"))
	if err != nil {
		t.Fatalf("open db: %v", err)
	}
	defer st.Close()

	var files []IndexedFile
	for i := 0; i < 150; i++ {
		files = append(files, IndexedFile{
			SiteID: "site1", DirPath: "/Photos", RemotePath: fmt.Sprintf("/Photos/000_%04d.jpg", i),
			Name: fmt.Sprintf("000_%04d.jpg", i), Size: 2048, CanWrite: true,
		})
	}
	files = append(files,
		IndexedFile{SiteID: "site1", DirPath: "/Movies", RemotePath: "/Movies/Interstellar.2014.mkv", Name: "Interstellar.2014.mkv", Size: 1024, CanWrite: true},
		IndexedFile{SiteID: "site1", DirPath: "/Music", RemotePath: "/Music/Jay - QiLiXiang.flac", Name: "Jay - QiLiXiang.flac", Size: 1024, CanWrite: true},
		IndexedFile{SiteID: "site1", DirPath: "/Books", RemotePath: "/Books/ThreeBody.epub", Name: "ThreeBody.epub", Size: 1024, CanWrite: true},
	)
	if err := st.UpsertIndexedFiles(ctx, files); err != nil {
		t.Fatalf("upsert: %v", err)
	}

	vids, err := st.QueryIndexedByExtensions(ctx, "site1", "/", []string{"mkv", "mp4"}, 10)
	if err != nil || len(vids) != 1 || vids[0].DirPath != "/Movies" {
		t.Fatalf("unexpected videos: %+v err=%v", vids, err)
	}

	if err := st.UpsertHighlight(ctx, BookHighlight{
		ID: "hl1", SiteID: "site1", RemotePath: "/Books/ThreeBody.epub",
		CFI: "epubcfi(/6/4!/4/2)", Color: "yellow", Quote: "给岁月以文明", Note: "经典",
	}); err != nil {
		t.Fatalf("upsert highlight: %v", err)
	}
	hls, err := st.ListHighlights(ctx, "site1", "/Books/ThreeBody.epub")
	if err != nil || len(hls) != 1 || hls[0].Quote != "给岁月以文明" {
		t.Fatalf("unexpected highlights: %+v err=%v", hls, err)
	}
}
