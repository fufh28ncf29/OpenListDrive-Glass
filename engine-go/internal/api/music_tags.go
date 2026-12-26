package api

import (
	"bytes"
	"encoding/binary"
	"path"
	"strconv"
	"strings"
	"unicode/utf16"
)

// AudioTagMeta holds metadata and optional embedded artwork extracted from an audio file header
// using pure Go (zero CGO, safe across Windows/macOS/iOS/Android) from a bounded HTTP Range read.
type AudioTagMeta struct {
	Title      string
	Artist     string
	Album      string
	TrackNum   int
	CoverBytes []byte
	CoverMime  string
}

// extractAudioHeaderMeta inspects ID3v2 (MP3/WAV/AIFF), FLAC, or MP4/M4A/ALAC container headers.
func extractAudioHeaderMeta(data []byte, fileName string) AudioTagMeta {
	var meta AudioTagMeta
	if len(data) >= 10 && string(data[:3]) == "ID3" {
		meta = parseID3v2(data)
	} else if len(data) >= 8 && string(data[:4]) == "fLaC" {
		meta = parseFLACHeader(data)
	} else if len(data) >= 12 && string(data[4:8]) == "ftyp" {
		meta = parseMP4AudioHeader(data)
	}

	if meta.Title == "" || meta.Artist == "" {
		a, t := guessTrackArtistTitle(fileName)
		if meta.Title == "" {
			meta.Title = t
		}
		if meta.Artist == "" {
			meta.Artist = a
		}
	}
	return meta
}

func guessTrackArtistTitle(fileName string) (artist, title string) {
	base := path.Base(fileName)
	ext := path.Ext(base)
	stem := strings.TrimSuffix(base, ext)
	stem = strings.TrimSpace(stem)
	// Strip leading track numbers like "01. ", "01 - ", "12_"
	i := 0
	for i < len(stem) && stem[i] >= '0' && stem[i] <= '9' {
		i++
	}
	if i > 0 && i <= 3 && i < len(stem) {
		rest := strings.TrimSpace(stem[i:])
		if strings.HasPrefix(rest, ".") || strings.HasPrefix(rest, "-") || strings.HasPrefix(rest, "_") {
			cand := strings.TrimSpace(rest[1:])
			if cand != "" {
				stem = cand
			}
		}
	}
	if parts := strings.SplitN(stem, " - ", 2); len(parts) == 2 {
		a := strings.TrimSpace(parts[0])
		t := strings.TrimSpace(parts[1])
		if a != "" && t != "" {
			return a, t
		}
	}
	if parts := strings.SplitN(stem, "－", 2); len(parts) == 2 {
		a := strings.TrimSpace(parts[0])
		t := strings.TrimSpace(parts[1])
		if a != "" && t != "" {
			return a, t
		}
	}
	return "", stem
}

func syncsafeUint32(b []byte) int {
	if len(b) < 4 {
		return 0
	}
	return int(b[0]&0x7F)<<21 | int(b[1]&0x7F)<<14 | int(b[2]&0x7F)<<7 | int(b[3]&0x7F)
}

func parseID3v2(data []byte) AudioTagMeta {
	var meta AudioTagMeta
	if len(data) < 10 || string(data[:3]) != "ID3" {
		return meta
	}
	ver := data[3]
	if ver < 3 || ver > 4 {
		return meta
	}
	flags := data[5]
	tagSize := syncsafeUint32(data[6:10])
	end := 10 + tagSize
	if end > len(data) {
		end = len(data)
	}
	pos := 10
	if flags&0x40 != 0 && pos+4 <= end { // extended header
		extSize := int(binary.BigEndian.Uint32(data[pos : pos+4]))
		if ver == 4 {
			extSize = syncsafeUint32(data[pos : pos+4])
		}
		if extSize > 0 && pos+extSize <= end {
			pos += extSize
		}
	}

	for pos+10 <= end {
		frameID := string(data[pos : pos+4])
		if frameID[0] == 0 {
			break
		}
		var frameSize int
		if ver == 4 {
			frameSize = syncsafeUint32(data[pos+4 : pos+8])
		} else {
			frameSize = int(binary.BigEndian.Uint32(data[pos+4 : pos+8]))
		}
		pos += 10
		if frameSize <= 0 || pos+frameSize > len(data) {
			break
		}
		payload := data[pos : pos+frameSize]
		pos += frameSize

		switch frameID {
		case "TIT2":
			if v := decodeID3Text(payload); v != "" {
				meta.Title = v
			}
		case "TPE1":
			if v := decodeID3Text(payload); v != "" {
				meta.Artist = v
			}
		case "TALB":
			if v := decodeID3Text(payload); v != "" {
				meta.Album = v
			}
		case "TRCK":
			if v := decodeID3Text(payload); v != "" {
				if slash := strings.IndexByte(v, '/'); slash >= 0 {
					v = v[:slash]
				}
				if n, err := strconv.Atoi(strings.TrimSpace(v)); err == nil && n > 0 {
					meta.TrackNum = n
				}
			}
		case "APIC":
			if len(meta.CoverBytes) == 0 {
				if img, mime := parseID3APIC(payload); len(img) > 64 {
					meta.CoverBytes = img
					meta.CoverMime = mime
				}
			}
		}
	}
	return meta
}

func decodeID3Text(payload []byte) string {
	if len(payload) < 2 {
		return ""
	}
	enc := payload[0]
	raw := payload[1:]
	switch enc {
	case 0: // ISO-8859-1 / UTF-8 fallback
		raw = bytes.TrimRight(raw, "\x00")
		return strings.TrimSpace(string(raw))
	case 3: // UTF-8
		raw = bytes.TrimRight(raw, "\x00")
		return strings.TrimSpace(string(raw))
	case 1, 2: // UTF-16 with or without BOM
		bo := binary.ByteOrder(binary.BigEndian)
		if len(raw) >= 2 {
			if raw[0] == 0xFF && raw[1] == 0xFE {
				bo = binary.LittleEndian
				raw = raw[2:]
			} else if raw[0] == 0xFE && raw[1] == 0xFF {
				bo = binary.BigEndian
				raw = raw[2:]
			}
		}
		n := len(raw) / 2
		u16 := make([]uint16, 0, n)
		for i := 0; i < n; i++ {
			v := bo.Uint16(raw[i*2 : i*2+2])
			if v == 0 {
				break
			}
			u16 = append(u16, v)
		}
		return strings.TrimSpace(string(utf16.Decode(u16)))
	default:
		return strings.TrimSpace(string(bytes.TrimRight(raw, "\x00")))
	}
}

func parseID3APIC(payload []byte) ([]byte, string) {
	if len(payload) < 10 {
		return nil, ""
	}
	enc := payload[0]
	mimeEnd := bytes.IndexByte(payload[1:], 0)
	if mimeEnd < 0 {
		return nil, ""
	}
	mime := strings.TrimSpace(string(payload[1 : 1+mimeEnd]))
	pos := 1 + mimeEnd + 1
	if pos+1 >= len(payload) {
		return nil, ""
	}
	pos++ // skip picture type byte
	// Skip null-terminated description
	if enc == 1 || enc == 2 {
		for pos+1 < len(payload) {
			if payload[pos] == 0 && payload[pos+1] == 0 {
				pos += 2
				break
			}
			pos += 2
		}
	} else {
		if idx := bytes.IndexByte(payload[pos:], 0); idx >= 0 {
			pos += idx + 1
		} else {
			return nil, ""
		}
	}
	if pos >= len(payload) {
		return nil, ""
	}
	img := make([]byte, len(payload)-pos)
	copy(img, payload[pos:])
	if mime == "" || mime == "-->" {
		return nil, ""
	}
	return img, mime
}

func parseFLACHeader(data []byte) AudioTagMeta {
	var meta AudioTagMeta
	if len(data) < 8 || string(data[:4]) != "fLaC" {
		return meta
	}
	pos := 4
	for pos+4 <= len(data) {
		hdr := data[pos]
		isLast := (hdr & 0x80) != 0
		blockType := hdr & 0x7F
		blockLen := int(data[pos+1])<<16 | int(data[pos+2])<<8 | int(data[pos+3])
		pos += 4
		if blockLen < 0 || pos+blockLen > len(data) {
			break
		}
		block := data[pos : pos+blockLen]
		pos += blockLen

		switch blockType {
		case 4: // VORBIS_COMMENT
			parseVorbisComment(block, &meta)
		case 6: // PICTURE
			if len(meta.CoverBytes) == 0 {
				if img, mime := parseFLACPicture(block); len(img) > 64 {
					meta.CoverBytes = img
					meta.CoverMime = mime
				}
			}
		}
		if isLast {
			break
		}
	}
	return meta
}

func parseVorbisComment(block []byte, meta *AudioTagMeta) {
	if len(block) < 8 {
		return
	}
	vendorLen := int(binary.LittleEndian.Uint32(block[0:4]))
	pos := 4 + vendorLen
	if pos+4 > len(block) {
		return
	}
	count := int(binary.LittleEndian.Uint32(block[pos : pos+4]))
	pos += 4
	if count > 512 {
		count = 512
	}
	for i := 0; i < count && pos+4 <= len(block); i++ {
		cLen := int(binary.LittleEndian.Uint32(block[pos : pos+4]))
		pos += 4
		if cLen < 0 || pos+cLen > len(block) {
			break
		}
		entry := string(block[pos : pos+cLen])
		pos += cLen
		eq := strings.IndexByte(entry, '=')
		if eq <= 0 {
			continue
		}
		k := strings.ToUpper(strings.TrimSpace(entry[:eq]))
		v := strings.TrimSpace(entry[eq+1:])
		if v == "" {
			continue
		}
		switch k {
		case "TITLE":
			meta.Title = v
		case "ARTIST", "ALBUMARTIST":
			if meta.Artist == "" || k == "ARTIST" {
				meta.Artist = v
			}
		case "ALBUM":
			meta.Album = v
		case "TRACKNUMBER":
			if slash := strings.IndexByte(v, '/'); slash >= 0 {
				v = v[:slash]
			}
			if n, err := strconv.Atoi(strings.TrimSpace(v)); err == nil && n > 0 {
				meta.TrackNum = n
			}
		}
	}
}

func parseFLACPicture(block []byte) ([]byte, string) {
	if len(block) < 32 {
		return nil, ""
	}
	pos := 4 // skip picture type
	mimeLen := int(binary.BigEndian.Uint32(block[pos : pos+4]))
	pos += 4
	if mimeLen < 0 || pos+mimeLen+4 > len(block) {
		return nil, ""
	}
	mime := string(block[pos : pos+mimeLen])
	pos += mimeLen
	descLen := int(binary.BigEndian.Uint32(block[pos : pos+4]))
	pos += 4
	if descLen < 0 || pos+descLen+20 > len(block) {
		return nil, ""
	}
	pos += descLen + 16 // skip description + width/height/depth/colors
	picLen := int(binary.BigEndian.Uint32(block[pos : pos+4]))
	pos += 4
	if picLen <= 64 || pos+picLen > len(block) {
		return nil, ""
	}
	img := make([]byte, picLen)
	copy(img, block[pos:pos+picLen])
	return img, mime
}

func parseMP4AudioHeader(data []byte) AudioTagMeta {
	var meta AudioTagMeta
	walkMP4Atoms(data, 0, len(data), 0, &meta)
	return meta
}

func walkMP4Atoms(data []byte, start, end, depth int, meta *AudioTagMeta) {
	if depth > 6 {
		return
	}
	pos := start
	for pos+8 <= end {
		size := int(binary.BigEndian.Uint32(data[pos : pos+4]))
		atom := string(data[pos+4 : pos+8])
		hdr := 8
		if size == 1 && pos+16 <= end {
			size = int(binary.BigEndian.Uint64(data[pos+8 : pos+16]))
			hdr = 16
		} else if size == 0 {
			size = end - pos
		}
		if size < hdr || pos+size > end {
			break
		}
		bodyStart := pos + hdr
		bodyEnd := pos + size
		switch atom {
		case "moov", "udta", "ilst":
			walkMP4Atoms(data, bodyStart, bodyEnd, depth+1, meta)
		case "meta":
			if bodyStart+4 <= bodyEnd {
				walkMP4Atoms(data, bodyStart+4, bodyEnd, depth+1, meta)
			}
		case "\xa9nam":
			if v := readMP4DataString(data[bodyStart:bodyEnd]); v != "" {
				meta.Title = v
			}
		case "\xa9ART", "aART":
			if v := readMP4DataString(data[bodyStart:bodyEnd]); v != "" && (meta.Artist == "" || atom == "\xa9ART") {
				meta.Artist = v
			}
		case "\xa9alb":
			if v := readMP4DataString(data[bodyStart:bodyEnd]); v != "" {
				meta.Album = v
			}
		case "covr":
			if len(meta.CoverBytes) == 0 {
				if img, mime := readMP4DataCover(data[bodyStart:bodyEnd]); len(img) > 64 {
					meta.CoverBytes = img
					meta.CoverMime = mime
				}
			}
		}
		pos += size
	}
}

func readMP4DataString(atomBody []byte) string {
	idx := bytes.Index(atomBody, []byte("data"))
	if idx < 0 || idx+12 >= len(atomBody) {
		return ""
	}
	return strings.TrimSpace(string(atomBody[idx+12:]))
}

func readMP4DataCover(atomBody []byte) ([]byte, string) {
	idx := bytes.Index(atomBody, []byte("data"))
	if idx < 4 || idx+12 >= len(atomBody) {
		return nil, ""
	}
	boxSize := int(binary.BigEndian.Uint32(atomBody[idx-4 : idx]))
	end := (idx - 4) + boxSize
	if end > len(atomBody) || end <= idx+12 {
		end = len(atomBody)
	}
	typeFlag := binary.BigEndian.Uint32(atomBody[idx+4 : idx+8])
	mime := "image/jpeg"
	if typeFlag == 14 {
		mime = "image/png"
	}
	img := make([]byte, end-(idx+12))
	copy(img, atomBody[idx+12:end])
	return img, mime
}

func audioFormatBadge(ext string) (badge string, lossless bool) {
	switch strings.ToLower(strings.TrimPrefix(ext, ".")) {
	case "flac":
		return "FLAC 无损", true
	case "alac":
		return "ALAC 无损", true
	case "wav":
		return "WAV 无损", true
	case "aiff", "aif":
		return "AIFF 无损", true
	case "m4a":
		return "AAC / ALAC", false
	case "opus":
		return "OPUS", false
	case "ogg":
		return "OGG", false
	case "aac":
		return "AAC", false
	case "mp3":
		return "MP3", false
	default:
		return strings.ToUpper(strings.TrimPrefix(ext, ".")), false
	}
}
