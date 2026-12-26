package syncmeta

import (
	"context"
	"encoding/json"
	"path/filepath"
	"testing"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
)

func TestTwoDeviceServerlessDeltaSyncAndConflictResolution(t *testing.T) {
	ctx := context.Background()
	stA, err := db.Open(filepath.Join(t.TempDir(), "device-a.db"))
	if err != nil {
		t.Fatalf("open A: %v", err)
	}
	defer stA.Close()

	stB, err := db.Open(filepath.Join(t.TempDir(), "device-b.db"))
	if err != nil {
		t.Fatalf("open B: %v", err)
	}
	defer stB.Close()

	cfgA := DefaultConfig("win-z13")
	cfgB := DefaultConfig("iphone-duo")

	// Device A records reading progress at t=200 and a highlight
	progA := db.PlaybackProgress{SiteID: "s1", RemotePath: "/Books/Dune.epub", Kind: "book", PositionSec: 0.55, DurationSec: 1.0, CfiOrPage: "epubcfi(/6/12)", DeviceID: "win-z13", UpdatedAt: 200}
	_ = stA.UpsertProgress(ctx, progA)
	rawP, _ := json.Marshal(progA)
	_, _ = stA.AppendSyncOutbox(ctx, db.SyncOutboxRow{EntityType: "progress", EntityKey: "s1|/Books/Dune.epub", Payload: string(rawP), DeviceID: "win-z13", UpdatedAt: 200})

	hlA := db.BookHighlight{ID: "hl-1", SiteID: "s1", RemotePath: "/Books/Dune.epub", CFI: "epubcfi(/6/12!/4)", Color: "green", Quote: "Fear is the mind-killer", CreatedAt: 200, UpdatedAt: 200}
	_ = stA.UpsertHighlight(ctx, hlA)
	rawH, _ := json.Marshal(hlA)
	_, _ = stA.AppendSyncOutbox(ctx, db.SyncOutboxRow{EntityType: "highlight", EntityKey: "hl-1", Payload: string(rawH), DeviceID: "win-z13", UpdatedAt: 200})

	// Device B had an OLDER progress (t=100) AND a manual-locked cinema match
	_ = stB.UpsertProgress(ctx, db.PlaybackProgress{SiteID: "s1", RemotePath: "/Books/Dune.epub", Kind: "book", PositionSec: 0.20, DurationSec: 1.0, CfiOrPage: "epubcfi(/6/4)", DeviceID: "iphone-duo", UpdatedAt: 100})
	_ = stB.UpsertEnrichment(ctx, db.MediaEnrichment{SiteID: "s1", RemotePath: "/Movies/X.mkv", Kind: "movie", Title: "User Manual Match", ManualLocked: true, Source: "manual", UpdatedAt: 150})

	// Device A also tries to sync an older auto-scrape for /Movies/X.mkv (ManualLocked=false, newer timestamp t=300)
	autoEnr := db.MediaEnrichment{SiteID: "s1", RemotePath: "/Movies/X.mkv", Kind: "movie", Title: "Wrong Auto Scrape", ManualLocked: false, Source: "tmdb", UpdatedAt: 300}
	rawE, _ := json.Marshal(autoEnr)
	_, _ = stA.AppendSyncOutbox(ctx, db.SyncOutboxRow{EntityType: "enrichment", EntityKey: "s1|/Movies/X.mkv", Payload: string(rawE), DeviceID: "win-z13", UpdatedAt: 300})

	// Export JSONL from A -> Apply on B
	delta, endSeq, count, err := ExportDeltaJSONL(ctx, stA, cfgA, 0, 100)
	if err != nil || count != 3 || endSeq != 3 {
		t.Fatalf("export failed: count=%d endSeq=%d err=%v", count, endSeq, err)
	}
	rep, err := ApplyPeerDeltaJSONL(ctx, stB, cfgB, "win-z13", delta)
	if err != nil {
		t.Fatalf("apply failed: %v", err)
	}
	if rep.Applied != 2 || rep.ConflictsResolved != 2 {
		t.Fatalf("unexpected pull report: %+v", rep)
	}

	// Verify progress updated to 0.55, highlight synced, AND manual-locked cinema match was protected!
	gotP, _ := stB.GetProgress(ctx, "s1", "/Books/Dune.epub")
	if gotP == nil || gotP.PositionSec != 0.55 {
		t.Fatalf("progress conflict not resolved to newer LWW: %+v", gotP)
	}
	hls, _ := stB.ListHighlights(ctx, "s1", "/Books/Dune.epub")
	if len(hls) != 1 || hls[0].Quote != "Fear is the mind-killer" {
		t.Fatalf("highlight missing after sync: %+v", hls)
	}
	enrs, _ := stB.ListEnrichments(ctx, "s1")
	if enrs["/Movies/X.mkv"].Title != "User Manual Match" {
		t.Fatalf("manual-locked match was overwritten by auto scrape: %+v", enrs["/Movies/X.mkv"])
	}
}

func TestPeerFavoritesPlaylistsRetryAndTombstones(t *testing.T) {
	ctx := context.Background()
	st, err := db.Open(filepath.Join(t.TempDir(), "peer.db"))
	if err != nil { t.Fatal(err) }
	defer st.Close()
	cfg := DefaultConfig("local")
	apply := func(seq int64, kind string, value any, deleted bool) {
		t.Helper()
		data, err := json.Marshal(value)
		if err != nil { t.Fatal(err) }
		raw, err := json.Marshal(DeltaRecord{Seq:seq, EntityType:kind, Data:data, Deleted:deleted, UpdatedAt:float64(seq)})
		if err != nil { t.Fatal(err) }
		if _, err := ApplyPeerDeltaJSONL(ctx, st, cfg, "peer", raw); err != nil { t.Fatal(err) }
	}
	fav := db.FavoriteRow{SiteID:"s", RemotePath:"/video"}
	pl := db.PlaylistRow{PlaylistID:"p", SiteID:"s", Name:"Music"}
	apply(1, "favorite", fav, false)
	apply(2, "playlist", pl, false)
	check := func(want int) {
		t.Helper()
		f, err := st.ListFavorites(ctx, "s", "")
		if err != nil || len(f) != want { t.Fatal("favorites", f, err) }
		p, err := st.ListPlaylists(ctx, "s", "")
		if err != nil || len(p) != want { t.Fatal("playlists", p, err) }
	}
	check(1)
	if _, err := ApplyPeerDeltaJSONL(ctx, st, cfg, "peer", []byte("{broken")); err == nil { t.Fatal("accepted invalid delta") }
	if n, err := st.GetPeerSeq(ctx, "peer"); err != nil || n != 2 { t.Fatal(n, err) }
	apply(3, "favorite", fav, true)
	apply(4, "playlist", pl, true)
	fav.UpdatedAt, pl.UpdatedAt = 1, 2
	apply(5, "favorite", fav, false)
	apply(6, "playlist", pl, false)
	check(0)
}

func TestScopedChangesRejectMixedOwnershipAndSeparateCursors(t *testing.T) {
	ctx := context.Background()
	st, err := db.Open(filepath.Join(t.TempDir(), "sites.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	cfg := DefaultConfig("phone")
	cfg.SiteID = "one"
	other := cfg
	other.SiteID = "two"
	otherRoot := cfg
	otherRoot.CloudRoot = "/another"
	if checkpoint(cfg, "peer") == checkpoint(other, "peer") || checkpoint(cfg, "peer") == checkpoint(otherRoot, "peer") {
		t.Fatal("cursor collision")
	}
	legacy := []byte(`{"seq":1,"entity_type":"favorite","data":{"site_id":"two","remote_path":"/private"}}`)
	if r, err := ApplyPeerDeltaJSONL(ctx, st, cfg, "peer", legacy); err != nil || r.SkippedScope != 1 {
		t.Fatal("mixed legacy log must be filtered", r, err)
	}
	if r, err := ApplyPeerDeltaJSONL(ctx, st, other, "peer", legacy); err != nil || r.Applied != 1 {
		t.Fatal("first site's cursor masked another site's change", r, err)
	}
	invalid := []byte(`{"seq":2,"source_site_id":"one","entity_type":"favorite","data":{"site_id":"two","remote_path":"/private"}}`)
	if _, err := ApplyPeerDeltaJSONL(ctx, st, cfg, "peer", invalid); err == nil {
		t.Fatal("mismatched envelope accepted")
	}
	if n, err := st.GetPeerSeq(ctx, checkpoint(cfg, "peer")); err != nil || n != 1 {
		t.Fatal("invalid change advanced cursor", n, err)
	}
	if err := st.UpsertScope(ctx, db.LibraryScope{SiteID: "two", ScopeID: "same", RootPath: "/safe", Kind: "books"}); err != nil {
		t.Fatal(err)
	}
	del := []byte(`{"seq":2,"source_site_id":"peer","entity_type":"scope","deleted":true,"data":{"site_id":"peer","scope_id":"same"}}`)
	if _, err := ApplyPeerDeltaJSONL(ctx, st, cfg, "peer", del); err != nil {
		t.Fatal(err)
	}
	if rows, err := st.ListScopes(ctx, "two", ""); err != nil || len(rows) != 1 {
		t.Fatal("cross-site deletion", rows, err)
	}
}
