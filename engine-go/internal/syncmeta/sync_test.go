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
