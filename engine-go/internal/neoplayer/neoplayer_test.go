package neoplayer

import "testing"

func TestExtractMediaBadges(t *testing.T) {
	b := ExtractMediaBadges("Dune.Part.Two.2024.2160p.UHD.BluRay.REMUX.DV.HDR10+.HEVC.Atmos.mkv")
	if b.Resolution != "4K" || b.Codec != "HEVC" || b.HDR != "Dolby Vision" || b.Audio != "Atmos" || b.Source != "REMUX" {
		t.Fatalf("unexpected badges: %+v", b)
	}
	if len(b.Pills) != 5 {
		t.Fatalf("expected 5 pills, got %+v", b.Pills)
	}
}

func TestParseWyzieAndDandanPayloads(t *testing.T) {
	wyzieRaw := `[{"id":"s1","url":"https://sub.wyzie.io/c/1.srt","format":"srt","language":"zh","display":"Chinese","source":"opensubtitles","media":"Dune"}]`
	subs, err := ParseWyzieSubtitlePayload([]byte(wyzieRaw))
	if err != nil || len(subs) != 1 || subs[0].Format != "srt" || subs[0].Language != "zh" {
		t.Fatalf("wyzie parse failed: %+v err=%v", subs, err)
	}

	dandanRaw := `{"comments":[{"p":"15.25,1,16777215,u1","m":"前方高能"},{"p":"3.50,5,16711680,u2","m":"OP好听"}]}`
	cmts, err := ParseDandanCommentsPayload([]byte(dandanRaw))
	if err != nil || len(cmts) != 2 || cmts[0].Text != "OP好听" || cmts[1].Text != "前方高能" {
		t.Fatalf("dandan parse failed: %+v err=%v", cmts, err)
	}

	sig := GenerateDandanSignature("app1", 1700000000, "/api/v2/search/episodes", "sec1")
	if len(sig) < 20 {
		t.Fatalf("expected base64 sha256 signature, got %q", sig)
	}

	sidecar := BuildSidecarSubtitlePath("/Movies/Dune (2024).mkv", "zh", "ass")
	if sidecar != "/Movies/Dune (2024).zh.ass" {
		t.Fatalf("unexpected sidecar path: %s", sidecar)
	}
}
