package lyrics

import "testing"

func TestParseYRCAndTranslation(t *testing.T) {
	yrc := "[12340,2100](12340,400,0)窗外(12740,500,0)的麻雀(13240,1200,0)在电线杆上多嘴\n"
	tr := "[00:12.40]The sparrows outside the window\n"
	lines := ParseAny(yrc, tr)
	if len(lines) != 1 {
		t.Fatalf("expected 1 YRC line, got %d", len(lines))
	}
	if lines[0].Text != "窗外的麻雀在电线杆上多嘴" {
		t.Fatalf("unexpected YRC text: %q", lines[0].Text)
	}
	if len(lines[0].Syllables) != 3 || lines[0].Syllables[1].StartMs != 12740 {
		t.Fatalf("expected 3 syllables with accurate timing, got %+v", lines[0].Syllables)
	}
	if lines[0].Translation != "The sparrows outside the window" {
		t.Fatalf("expected matched translation, got %q", lines[0].Translation)
	}
}

func TestParseEnhancedLRCAndTTML(t *testing.T) {
	elrc := "[00:05.00]<00:05.00>Hello <00:05.45>world <00:06.10>now\n"
	el := ParseAny(elrc, "")
	if len(el) != 1 || len(el[0].Syllables) != 3 || el[0].Syllables[1].StartMs != 5450 {
		t.Fatalf("enhanced LRC parse failed: %+v", el)
	}

	ttml := `<tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata"><body><div><p begin="00:10.500" end="00:13.000"><span begin="00:10.500" end="00:11.200">Star</span><span begin="00:11.200" end="00:12.500">light</span><span ttm:role="x-translation">星光</span></p></div></body></tt>`
	tl := ParseAny(ttml, "")
	if len(tl) != 1 || tl[0].Text != "Starlight" || len(tl[0].Syllables) != 2 || tl[0].Translation != "星光" {
		t.Fatalf("TTML parse failed: %+v", tl)
	}
}
