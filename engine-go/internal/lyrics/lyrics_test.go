package lyrics

import "testing"

func TestParseLRCWithTranslation(t *testing.T) {
	main := "[00:12.34]First line\n[00:25.50]Second line"
	trans := "[00:12.34]第一行\n[00:25.50]第二行"
	lines := ParseLRC(main, trans)
	if len(lines) != 2 {
		t.Fatalf("expected 2 lines, got %d", len(lines))
	}
	if lines[0].TimeMs != 12340 || lines[0].Translation != "第一行" {
		t.Fatalf("unexpected line[0]: %+v", lines[0])
	}
	artist, title := GuessArtistAndTitle("03. 周杰伦 - 七里香.flac")
	if artist != "周杰伦" || title != "七里香" {
		t.Fatalf("unexpected guess: %q / %q", artist, title)
	}
}
