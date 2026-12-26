package api

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"image"
	"image/color"
	_ "image/gif"
	"image/jpeg"
	_ "image/png"
	"math"
	"strings"
	"time"
)

// PhotoExifInfo holds structured EXIF & GPS metadata parsed directly from a 64 KiB image header.
type PhotoExifInfo struct {
	TakenAt      string   `json:"taken_at,omitempty"`
	TakenUnix    int64    `json:"taken_unix,omitempty"`
	Width        int      `json:"width,omitempty"`
	Height       int      `json:"height,omitempty"`
	Orientation  int      `json:"orientation,omitempty"`
	CameraMake   string   `json:"camera_make,omitempty"`
	CameraModel  string   `json:"camera_model,omitempty"`
	CameraSummary string  `json:"camera_summary,omitempty"`
	LensModel    string   `json:"lens_model,omitempty"`
	Exposure     string   `json:"exposure_summary,omitempty"`
	GPSLatitude  *float64 `json:"gps_lat,omitempty"`
	GPSLongitude *float64 `json:"gps_lon,omitempty"`
}

// parseJpegExifHeader extracts EXIF, orientation, camera, exposure & GPS from JPEG APP1 bytes
// OR ISO BMFF (Apple HEIC/HEIF) Exif payload using pure Go (zero CGO, safe across all 4 platforms).
func parseJpegExifHeader(data []byte) PhotoExifInfo {
	var info PhotoExifInfo
	if len(data) < 12 {
		return info
	}

	// Support ISO BMFF (Apple HEIC / HEIF) where TIFF block appears right after "Exif\x00\x00"
	if data[0] != 0xFF || data[1] != 0xD8 {
		if idx := bytes.Index(data, []byte("Exif\x00\x00")); idx >= 0 && idx+14 < len(data) {
			parseTiffBlock(data[idx+6:], &info)
			finalizeExifInfo(&info)
		}
		return info
	}

	pos := 2
	for pos+4 <= len(data) {
		if data[pos] != 0xFF {
			break
		}
		for pos < len(data) && data[pos] == 0xFF {
			pos++
		}
		if pos >= len(data) {
			break
		}
		marker := data[pos]
		pos++
		if marker == 0xD9 || marker == 0xDA { // EOI / SOS
			break
		}
		if pos+2 > len(data) {
			break
		}
		segLen := int(binary.BigEndian.Uint16(data[pos : pos+2]))
		if segLen < 2 || pos+segLen > len(data) {
			break
		}
		seg := data[pos+2 : pos+segLen]
		pos += segLen

		// SOF0 / SOF2 frame dimensions fallback
		if (marker == 0xC0 || marker == 0xC1 || marker == 0xC2) && len(seg) >= 5 {
			h := int(binary.BigEndian.Uint16(seg[1:3]))
			w := int(binary.BigEndian.Uint16(seg[3:5]))
			if w > 0 && h > 0 && info.Width == 0 {
				info.Width = w
				info.Height = h
			}
		}

		// APP1 Exif\0\0
		if marker == 0xE1 && len(seg) > 14 && bytes.HasPrefix(seg, []byte("Exif\x00\x00")) {
			parseTiffBlock(seg[6:], &info)
		}
	}

	finalizeExifInfo(&info)
	return info
}

func finalizeExifInfo(info *PhotoExifInfo) {
	// Swap dimensions if rotated 90/270 degrees
	if (info.Orientation == 5 || info.Orientation == 6 || info.Orientation == 7 || info.Orientation == 8) &&
		info.Width > 0 && info.Height > 0 && info.Width > info.Height {
		info.Width, info.Height = info.Height, info.Width
	}

	makeStr := strings.TrimSpace(info.CameraMake)
	modelStr := strings.TrimSpace(info.CameraModel)
	if modelStr != "" {
		if makeStr != "" && !strings.Contains(strings.ToLower(modelStr), strings.ToLower(makeStr)) {
			info.CameraSummary = makeStr + " " + modelStr
		} else {
			info.CameraSummary = modelStr
		}
	} else if makeStr != "" {
		info.CameraSummary = makeStr
	}
}

// extractEmbeddedExifJpeg locates the largest valid embedded JPEG preview (>= 120px) inside
// a HEIC / HEIF / DNG binary container as a zero-FFmpeg pure-Go fallback.
func extractEmbeddedExifJpeg(raw []byte, maxWidth int) ([]byte, bool) {
	if len(raw) < 256 {
		return nil, false
	}
	var bestBytes []byte
	bestPixels := 0
	searchFrom := 0
	soi := []byte{0xFF, 0xD8, 0xFF}
	eoi := []byte{0xFF, 0xD9}

	for attempts := 0; attempts < 12 && searchFrom < len(raw)-64; attempts++ {
		rel := bytes.Index(raw[searchFrom:], soi)
		if rel < 0 {
			break
		}
		start := searchFrom + rel
		searchFrom = start + 3
		// Limit candidate slice to 4 MiB to keep pure-Go scan fast
		limitEnd := start + 4<<20
		if limitEnd > len(raw) {
			limitEnd = len(raw)
		}
		endRel := bytes.Index(raw[start+3:limitEnd], eoi)
		if endRel < 0 {
			continue
		}
		cand := raw[start : start+3+endRel+2]
		if len(cand) < 1024 {
			continue
		}
		cfg, _, err := image.DecodeConfig(bytes.NewReader(cand))
		if err != nil || cfg.Width < 120 || cfg.Height < 120 {
			continue
		}
		if px := cfg.Width * cfg.Height; px > bestPixels {
			if resized, _, _, ok := buildResizedJpegThumbnail(cand, maxWidth); ok && len(resized) > 128 {
				bestPixels = px
				bestBytes = resized
			}
		}
	}
	if len(bestBytes) > 128 {
		return bestBytes, true
	}
	return nil, false
}

func parseTiffBlock(tiff []byte, info *PhotoExifInfo) {
	if len(tiff) < 8 {
		return
	}
	var bo binary.ByteOrder
	switch string(tiff[0:2]) {
	case "II":
		bo = binary.LittleEndian
	case "MM":
		bo = binary.BigEndian
	default:
		return
	}
	if bo.Uint16(tiff[2:4]) != 42 {
		return
	}
	ifd0Off := int(bo.Uint32(tiff[4:8]))
	var exifIFD, gpsIFD int
	walkIFD(tiff, bo, ifd0Off, func(tag uint16, typ uint16, cnt uint32, valOff int) {
		switch tag {
		case 0x010F: // Make
			info.CameraMake = readAscii(tiff, valOff, cnt)
		case 0x0110: // Model
			info.CameraModel = readAscii(tiff, valOff, cnt)
		case 0x0112: // Orientation
			if v, ok := readUintVal(tiff, bo, typ, valOff); ok && v >= 1 && v <= 8 {
				info.Orientation = int(v)
			}
		case 0x0132: // DateTime
			if info.TakenAt == "" {
				setExifTime(readAscii(tiff, valOff, cnt), info)
			}
		case 0x8769: // ExifOffset
			if v, ok := readUintVal(tiff, bo, typ, valOff); ok {
				exifIFD = int(v)
			}
		case 0x8825: // GPSInfo
			if v, ok := readUintVal(tiff, bo, typ, valOff); ok {
				gpsIFD = int(v)
			}
		}
	})

	var focal, fnum, expTime string
	var iso int
	if exifIFD > 0 {
		walkIFD(tiff, bo, exifIFD, func(tag uint16, typ uint16, cnt uint32, valOff int) {
			switch tag {
			case 0x9003: // DateTimeOriginal
				setExifTime(readAscii(tiff, valOff, cnt), info)
			case 0x9004: // DateTimeDigitized
				if info.TakenAt == "" {
					setExifTime(readAscii(tiff, valOff, cnt), info)
				}
			case 0xA002: // PixelXDimension
				if v, ok := readUintVal(tiff, bo, typ, valOff); ok && v > 0 {
					info.Width = int(v)
				}
			case 0xA003: // PixelYDimension
				if v, ok := readUintVal(tiff, bo, typ, valOff); ok && v > 0 {
					info.Height = int(v)
				}
			case 0xA434: // LensModel
				info.LensModel = readAscii(tiff, valOff, cnt)
			case 0x829A: // ExposureTime
				if num, den, ok := readRational(tiff, bo, valOff); ok && den > 0 && num > 0 {
					if num < den {
						expTime = fmt.Sprintf("1/%ds", int(math.Round(float64(den)/float64(num))))
					} else {
						expTime = fmt.Sprintf("%.1fs", float64(num)/float64(den))
					}
				}
			case 0x829D: // FNumber
				if num, den, ok := readRational(tiff, bo, valOff); ok && den > 0 && num > 0 {
					fnum = fmt.Sprintf("f/%.1f", float64(num)/float64(den))
				}
			case 0x920A: // FocalLength
				if num, den, ok := readRational(tiff, bo, valOff); ok && den > 0 && num > 0 {
					focal = fmt.Sprintf("%.0fmm", float64(num)/float64(den))
				}
			case 0x8827: // ISOSpeedRatings
				if v, ok := readUintVal(tiff, bo, typ, valOff); ok && v > 0 {
					iso = int(v)
				}
			}
		})
	}

	var parts []string
	if focal != "" {
		parts = append(parts, focal)
	}
	if fnum != "" {
		parts = append(parts, fnum)
	}
	if expTime != "" {
		parts = append(parts, expTime)
	}
	if iso > 0 {
		parts = append(parts, fmt.Sprintf("ISO %d", iso))
	}
	info.Exposure = strings.Join(parts, " · ")

	if gpsIFD > 0 {
		var latRef, lonRef string
		var latVals, lonVals []float64
		walkIFD(tiff, bo, gpsIFD, func(tag uint16, typ uint16, cnt uint32, valOff int) {
			switch tag {
			case 0x0001:
				latRef = readAscii(tiff, valOff, cnt)
			case 0x0002:
				latVals = readRationalSlice(tiff, bo, valOff, cnt)
			case 0x0003:
				lonRef = readAscii(tiff, valOff, cnt)
			case 0x0004:
				lonVals = readRationalSlice(tiff, bo, valOff, cnt)
			}
		})
		if len(latVals) == 3 && len(lonVals) == 3 {
			lat := latVals[0] + latVals[1]/60.0 + latVals[2]/3600.0
			lon := lonVals[0] + lonVals[1]/60.0 + lonVals[2]/3600.0
			if strings.EqualFold(latRef, "S") {
				lat = -lat
			}
			if strings.EqualFold(lonRef, "W") {
				lon = -lon
			}
			if !math.IsNaN(lat) && !math.IsNaN(lon) && math.Abs(lat) <= 90 && math.Abs(lon) <= 180 && (lat != 0 || lon != 0) {
				info.GPSLatitude = &lat
				info.GPSLongitude = &lon
			}
		}
	}
}

func walkIFD(tiff []byte, bo binary.ByteOrder, off int, fn func(tag, typ uint16, cnt uint32, valOff int)) {
	if off < 0 || off+2 > len(tiff) {
		return
	}
	count := int(bo.Uint16(tiff[off : off+2]))
	if count <= 0 || count > 256 {
		return
	}
	base := off + 2
	for i := 0; i < count; i++ {
		e := base + i*12
		if e+12 > len(tiff) {
			break
		}
		tag := bo.Uint16(tiff[e : e+2])
		typ := bo.Uint16(tiff[e+2 : e+4])
		cnt := bo.Uint32(tiff[e+4 : e+8])
		byteSize := int(cnt) * tiffTypeSize(typ)
		valOff := e + 8
		if byteSize > 4 {
			valOff = int(bo.Uint32(tiff[e+8 : e+12]))
		}
		if valOff >= 0 && valOff < len(tiff) {
			fn(tag, typ, cnt, valOff)
		}
	}
}

func tiffTypeSize(typ uint16) int {
	switch typ {
	case 1, 2, 6, 7:
		return 1
	case 3, 8:
		return 2
	case 4, 9, 11:
		return 4
	case 5, 10, 12:
		return 8
	default:
		return 1
	}
}

func readAscii(tiff []byte, off int, cnt uint32) string {
	if off < 0 || off >= len(tiff) || cnt == 0 {
		return ""
	}
	end := off + int(cnt)
	if end > len(tiff) {
		end = len(tiff)
	}
	return strings.TrimSpace(strings.TrimRight(string(tiff[off:end]), "\x00"))
}

func readUintVal(tiff []byte, bo binary.ByteOrder, typ uint16, off int) (uint32, bool) {
	if typ == 3 && off+2 <= len(tiff) {
		return uint32(bo.Uint16(tiff[off : off+2])), true
	}
	if typ == 4 && off+4 <= len(tiff) {
		return bo.Uint32(tiff[off : off+4]), true
	}
	return 0, false
}

func readRational(tiff []byte, bo binary.ByteOrder, off int) (uint32, uint32, bool) {
	if off < 0 || off+8 > len(tiff) {
		return 0, 0, false
	}
	return bo.Uint32(tiff[off : off+4]), bo.Uint32(tiff[off+4 : off+8]), true
}

func readRationalSlice(tiff []byte, bo binary.ByteOrder, off int, cnt uint32) []float64 {
	if cnt == 0 || cnt > 8 {
		return nil
	}
	out := make([]float64, 0, cnt)
	for i := 0; i < int(cnt); i++ {
		num, den, ok := readRational(tiff, bo, off+i*8)
		if !ok || den == 0 {
			return nil
		}
		out = append(out, float64(num)/float64(den))
	}
	return out
}

func setExifTime(raw string, info *PhotoExifInfo) {
	raw = strings.TrimSpace(raw)
	if len(raw) < 19 {
		return
	}
	if ts, err := time.ParseInLocation("2006:01:02 15:04:05", raw[:19], time.Local); err == nil && ts.Year() >= 1970 {
		info.TakenAt = ts.Format(time.RFC3339)
		info.TakenUnix = ts.Unix()
	}
}

// buildResizedJpegThumbnail decodes JPEG/PNG/GIF bytes, applies EXIF orientation (so iPhone portrait photos
// are NEVER rotated sideways!), downscales smoothly via bilinear interpolation to <= maxWidth px,
// and encodes compact JPEG (typically 16–28 KB vs 8–20 MB original).
func buildResizedJpegThumbnail(raw []byte, maxWidth int) ([]byte, int, int, bool) {
	if maxWidth < 120 {
		maxWidth = 380
	}
	if maxWidth > 800 {
		maxWidth = 800
	}

	orientation := 1
	if len(raw) >= 12 && raw[0] == 0xFF && raw[1] == 0xD8 {
		ex := parseJpegExifHeader(raw)
		if ex.Orientation >= 1 && ex.Orientation <= 8 {
			orientation = ex.Orientation
		}
	}

	src, _, err := image.Decode(bytes.NewReader(raw))
	if err != nil {
		return nil, 0, 0, false
	}
	if orientation != 1 {
		src = applyExifOrientation(src, orientation)
	}

	b := src.Bounds()
	sw, sh := b.Dx(), b.Dy()
	if sw <= 0 || sh <= 0 {
		return nil, 0, 0, false
	}

	dst := src
	dw, dh := sw, sh
	if sw > maxWidth || sh > maxWidth*2 {
		scale := float64(maxWidth) / float64(sw)
		if sh > sw && int(float64(sh)*scale) > maxWidth*2 {
			scale = float64(maxWidth*2) / float64(sh)
		}
		dw = int(math.Max(1, math.Round(float64(sw)*scale)))
		dh = int(math.Max(1, math.Round(float64(sh)*scale)))
		dst = resizeBilinearRGBA(src, dw, dh)
	}

	var out bytes.Buffer
	if err := jpeg.Encode(&out, dst, &jpeg.Options{Quality: 82}); err != nil {
		return nil, 0, 0, false
	}
	return out.Bytes(), dw, dh, true
}

func resizeBilinearRGBA(src image.Image, dw, dh int) *image.RGBA {
	sb := src.Bounds()
	sw, sh := sb.Dx(), sb.Dy()
	dst := image.NewRGBA(image.Rect(0, 0, dw, dh))
	if sw <= 0 || sh <= 0 || dw <= 0 || dh <= 0 {
		return dst
	}
	xRatio := float64(sw) / float64(dw)
	yRatio := float64(sh) / float64(dh)

	for y := 0; y < dh; y++ {
		sy := (float64(y)+0.5)*yRatio - 0.5
		if sy < 0 {
			sy = 0
		}
		y0 := int(math.Floor(sy))
		y1 := y0 + 1
		if y0 >= sh-1 {
			y0 = sh - 1
			y1 = sh - 1
		}
		wy := sy - float64(y0)

		for x := 0; x < dw; x++ {
			sx := (float64(x)+0.5)*xRatio - 0.5
			if sx < 0 {
				sx = 0
			}
			x0 := int(math.Floor(sx))
			x1 := x0 + 1
			if x0 >= sw-1 {
				x0 = sw - 1
				x1 = sw - 1
			}
			wx := sx - float64(x0)

			r00, g00, b00, _ := src.At(sb.Min.X+x0, sb.Min.Y+y0).RGBA()
			r10, g10, b10, _ := src.At(sb.Min.X+x1, sb.Min.Y+y0).RGBA()
			r01, g01, b01, _ := src.At(sb.Min.X+x0, sb.Min.Y+y1).RGBA()
			r11, g11, b11, _ := src.At(sb.Min.X+x1, sb.Min.Y+y1).RGBA()

			w00 := (1 - wx) * (1 - wy)
			w10 := wx * (1 - wy)
			w01 := (1 - wx) * wy
			w11 := wx * wy

			r := uint8(math.Min(255, (float64(r00)*w00+float64(r10)*w10+float64(r01)*w01+float64(r11)*w11)/257.0))
			g := uint8(math.Min(255, (float64(g00)*w00+float64(g10)*w10+float64(g01)*w01+float64(g11)*w11)/257.0))
			bl := uint8(math.Min(255, (float64(b00)*w00+float64(b10)*w10+float64(b01)*w01+float64(b11)*w11)/257.0))
			dst.SetRGBA(x, y, color.RGBA{R: r, G: g, B: bl, A: 255})
		}
	}
	return dst
}

func applyExifOrientation(src image.Image, orient int) image.Image {
	b := src.Bounds()
	sw, sh := b.Dx(), b.Dy()
	switch orient {
	case 2: // Flip H
		dst := image.NewRGBA(image.Rect(0, 0, sw, sh))
		for y := 0; y < sh; y++ {
			for x := 0; x < sw; x++ {
				dst.Set(sw-1-x, y, src.At(b.Min.X+x, b.Min.Y+y))
			}
		}
		return dst
	case 3: // Rotate 180
		dst := image.NewRGBA(image.Rect(0, 0, sw, sh))
		for y := 0; y < sh; y++ {
			for x := 0; x < sw; x++ {
				dst.Set(sw-1-x, sh-1-y, src.At(b.Min.X+x, b.Min.Y+y))
			}
		}
		return dst
	case 4: // Flip V
		dst := image.NewRGBA(image.Rect(0, 0, sw, sh))
		for y := 0; y < sh; y++ {
			for x := 0; x < sw; x++ {
				dst.Set(x, sh-1-y, src.At(b.Min.X+x, b.Min.Y+y))
			}
		}
		return dst
	case 6: // Rotate 90 CW
		dst := image.NewRGBA(image.Rect(0, 0, sh, sw))
		for y := 0; y < sh; y++ {
			for x := 0; x < sw; x++ {
				dst.Set(sh-1-y, x, src.At(b.Min.X+x, b.Min.Y+y))
			}
		}
		return dst
	case 8: // Rotate 270 CW (90 CCW)
		dst := image.NewRGBA(image.Rect(0, 0, sh, sw))
		for y := 0; y < sh; y++ {
			for x := 0; x < sw; x++ {
				dst.Set(y, sw-1-x, src.At(b.Min.X+x, b.Min.Y+y))
			}
		}
		return dst
	case 5: // Transpose
		dst := image.NewRGBA(image.Rect(0, 0, sh, sw))
		for y := 0; y < sh; y++ {
			for x := 0; x < sw; x++ {
				dst.Set(y, x, src.At(b.Min.X+x, b.Min.Y+y))
			}
		}
		return dst
	case 7: // Transverse
		dst := image.NewRGBA(image.Rect(0, 0, sh, sw))
		for y := 0; y < sh; y++ {
			for x := 0; x < sw; x++ {
				dst.Set(sh-1-y, sw-1-x, src.At(b.Min.X+x, b.Min.Y+y))
			}
		}
		return dst
	default:
		return src
	}
}
