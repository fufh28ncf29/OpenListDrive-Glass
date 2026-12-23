using System.Buffers.Binary;
using System.Globalization;
using System.Text;

namespace OpenListDrive.App.Views;

public sealed record PhotoExifInfo(
    DateTimeOffset? TakenAt = null,
    int PixelWidth = 0,
    int PixelHeight = 0,
    string? CameraMake = null,
    string? CameraModel = null,
    string? LensModel = null,
    string? FocalLength = null,
    string? Aperture = null,
    string? ExposureTime = null,
    int? Iso = null,
    double? GpsLatitude = null,
    double? GpsLongitude = null)
{
    public string? CameraSummary
    {
        get
        {
            var make = CameraMake?.Trim();
            var model = CameraModel?.Trim();
            if (string.IsNullOrEmpty(make) && string.IsNullOrEmpty(model)) return null;
            if (!string.IsNullOrEmpty(make) && !string.IsNullOrEmpty(model))
                return model.Contains(make, StringComparison.OrdinalIgnoreCase) ? model : $"{make} {model}";
            return model ?? make;
        }
    }

    public string? ExposureSummary
    {
        get
        {
            var parts = new List<string>(4);
            if (!string.IsNullOrEmpty(FocalLength)) parts.Add(FocalLength);
            if (!string.IsNullOrEmpty(Aperture)) parts.Add(Aperture);
            if (!string.IsNullOrEmpty(ExposureTime)) parts.Add(ExposureTime);
            if (Iso is > 0) parts.Add($"ISO {Iso}");
            return parts.Count > 0 ? string.Join(" · ", parts) : null;
        }
    }

    public string? ResolutionText
    {
        get
        {
            if (PixelWidth <= 0 || PixelHeight <= 0) return null;
            var mp = (PixelWidth * (double)PixelHeight) / 1_000_000.0;
            return mp >= 1.0 ? $"{PixelWidth} × {PixelHeight} ({mp:F1} MP)" : $"{PixelWidth} × {PixelHeight}";
        }
    }
}

/// <summary>
/// Zero-dependency pure-.NET JPEG/TIFF EXIF + GPS metadata parser operating strictly on the first 64 KiB Range header.
/// </summary>
internal static class PhotoExifReader
{
    public static PhotoExifInfo ParseFromHeaderBytes(ReadOnlySpan<byte> data)
    {
        if (data.Length < 16) return new PhotoExifInfo();
        try
        {
            // JPEG SOI (FF D8)
            if (data[0] == 0xFF && data[1] == 0xD8)
            {
                int pos = 2;
                int sofW = 0, sofH = 0;
                PhotoExifInfo? exif = null;
                while (pos + 4 <= data.Length)
                {
                    if (data[pos] != 0xFF) { pos++; continue; }
                    while (pos < data.Length && data[pos] == 0xFF) pos++;
                    if (pos >= data.Length) break;
                    byte marker = data[pos++];
                    if (marker == 0xD9 || marker == 0xDA) break; // EOI or SOS
                    if (pos + 2 > data.Length) break;
                    int segLen = BinaryPrimitives.ReadUInt16BigEndian(data.Slice(pos, 2));
                    if (segLen < 2 || pos + segLen > data.Length) break;

                    // APP1 EXIF
                    if (marker == 0xE1 && segLen > 8)
                    {
                        var seg = data.Slice(pos + 2, segLen - 2);
                        if (seg.Length > 6 && seg[0] == 'E' && seg[1] == 'x' && seg[2] == 'i' && seg[3] == 'f' && seg[4] == 0 && seg[5] == 0)
                        {
                            exif = ParseTiff(seg.Slice(6));
                        }
                    }
                    // SOF0 / SOF2 dimensions fallback
                    else if ((marker == 0xC0 || marker == 0xC2) && segLen >= 9)
                    {
                        sofH = BinaryPrimitives.ReadUInt16BigEndian(data.Slice(pos + 3, 2));
                        sofW = BinaryPrimitives.ReadUInt16BigEndian(data.Slice(pos + 5, 2));
                    }

                    pos += segLen;
                }

                if (exif is not null)
                {
                    if (exif.PixelWidth <= 0 && sofW > 0)
                        exif = exif with { PixelWidth = sofW, PixelHeight = sofH };
                    return exif;
                }
                if (sofW > 0) return new PhotoExifInfo(PixelWidth: sofW, PixelHeight: sofH);
            }
            // PNG signature
            else if (data.Length >= 24 && data[0] == 0x89 && data[1] == 0x50 && data[2] == 0x4E && data[3] == 0x47)
            {
                int w = BinaryPrimitives.ReadInt32BigEndian(data.Slice(16, 4));
                int h = BinaryPrimitives.ReadInt32BigEndian(data.Slice(20, 4));
                if (w > 0 && h > 0) return new PhotoExifInfo(PixelWidth: w, PixelHeight: h);
            }
        }
        catch { }

        return new PhotoExifInfo();
    }

    private static PhotoExifInfo ParseTiff(ReadOnlySpan<byte> tiff)
    {
        if (tiff.Length < 12) return new PhotoExifInfo();
        bool littleEndian = tiff[0] == 'I' && tiff[1] == 'I';
        if (!littleEndian && !(tiff[0] == 'M' && tiff[1] == 'M')) return new PhotoExifInfo();

        uint ifd0 = ReadU32(tiff, 4, littleEndian);
        DateTimeOffset? takenAt = null;
        int w = 0, h = 0;
        string? make = null, model = null, lens = null, focal = null, aperture = null, exposure = null;
        int? iso = null;
        double? lat = null, lon = null;
        uint exifIfdOffset = 0, gpsIfdOffset = 0;

        if (ifd0 <= (uint)(tiff.Length - 2))
        {
            int pos = (int)ifd0;
            ushort count0 = ReadU16(tiff, pos, littleEndian);
            pos += 2;
            for (int i = 0; i < count0 && pos + 12 <= tiff.Length; i++, pos += 12)
            {
                ushort tag = ReadU16(tiff, pos, littleEndian);
                ushort type = ReadU16(tiff, pos + 2, littleEndian);
                uint num = ReadU32(tiff, pos + 4, littleEndian);
                int valOff = pos + 8;
                switch (tag)
                {
                    case 0x010F: make = ReadAscii(tiff, type, num, valOff); break;
                    case 0x0110: model = ReadAscii(tiff, type, num, valOff); break;
                    case 0x0132: takenAt ??= ParseExifDate(ReadAscii(tiff, type, num, valOff)); break;
                    case 0x8769: exifIfdOffset = ReadU32(tiff, valOff, littleEndian); break;
                    case 0x8825: gpsIfdOffset = ReadU32(tiff, valOff, littleEndian); break;
                }
            }
        }

        if (exifIfdOffset > 0 && exifIfdOffset <= (uint)(tiff.Length - 2))
        {
            int pos = (int)exifIfdOffset;
            ushort countE = ReadU16(tiff, pos, littleEndian);
            pos += 2;
            for (int i = 0; i < countE && pos + 12 <= tiff.Length; i++, pos += 12)
            {
                ushort tag = ReadU16(tiff, pos, littleEndian);
                ushort type = ReadU16(tiff, pos + 2, littleEndian);
                uint num = ReadU32(tiff, pos + 4, littleEndian);
                int valOff = pos + 8;
                switch (tag)
                {
                    case 0x9003: // DateTimeOriginal
                        takenAt = ParseExifDate(ReadAscii(tiff, type, num, valOff)) ?? takenAt;
                        break;
                    case 0x9004: // DateTimeDigitized
                        takenAt ??= ParseExifDate(ReadAscii(tiff, type, num, valOff));
                        break;
                    case 0xA434: lens = ReadAscii(tiff, type, num, valOff); break;
                    case 0xA002: w = (int)ReadScalarInt(tiff, type, valOff, littleEndian); break;
                    case 0xA003: h = (int)ReadScalarInt(tiff, type, valOff, littleEndian); break;
                    case 0x8827: iso = (int)ReadScalarInt(tiff, type, valOff, littleEndian); break;
                    case 0x920A:
                        if (ReadRational(tiff, valOff, littleEndian) is double fl && fl > 0)
                            focal = $"{Math.Round(fl):0}mm";
                        break;
                    case 0x829D:
                        if (ReadRational(tiff, valOff, littleEndian) is double fn && fn > 0)
                            aperture = $"f/{fn:0.0}";
                        break;
                    case 0x829A:
                        if (ReadRational(tiff, valOff, littleEndian) is double exp && exp > 0)
                            exposure = exp < 1.0 ? $"1/{Math.Max(1, (int)Math.Round(1.0 / exp))}s" : $"{exp:0.0}s";
                        break;
                }
            }
        }

        if (gpsIfdOffset > 0 && gpsIfdOffset <= (uint)(tiff.Length - 2))
        {
            string? latRef = null, lonRef = null;
            int pos = (int)gpsIfdOffset;
            ushort countG = ReadU16(tiff, pos, littleEndian);
            pos += 2;
            for (int i = 0; i < countG && pos + 12 <= tiff.Length; i++, pos += 12)
            {
                ushort tag = ReadU16(tiff, pos, littleEndian);
                ushort type = ReadU16(tiff, pos + 2, littleEndian);
                uint num = ReadU32(tiff, pos + 4, littleEndian);
                int valOff = pos + 8;
                switch (tag)
                {
                    case 0x0001: latRef = ReadAscii(tiff, type, num, valOff); break;
                    case 0x0002: lat = ReadGpsCoord(tiff, valOff, littleEndian); break;
                    case 0x0003: lonRef = ReadAscii(tiff, type, num, valOff); break;
                    case 0x0004: lon = ReadGpsCoord(tiff, valOff, littleEndian); break;
                }
            }
            if (lat.HasValue && string.Equals(latRef, "S", StringComparison.OrdinalIgnoreCase)) lat = -Math.Abs(lat.Value);
            if (lon.HasValue && string.Equals(lonRef, "W", StringComparison.OrdinalIgnoreCase)) lon = -Math.Abs(lon.Value);
        }

        return new PhotoExifInfo(takenAt, w, h, make, model, lens, focal, aperture, exposure, iso, lat, lon);
    }

    private static ushort ReadU16(ReadOnlySpan<byte> b, int off, bool le)
        => le ? BinaryPrimitives.ReadUInt16LittleEndian(b.Slice(off, 2)) : BinaryPrimitives.ReadUInt16BigEndian(b.Slice(off, 2));

    private static uint ReadU32(ReadOnlySpan<byte> b, int off, bool le)
        => le ? BinaryPrimitives.ReadUInt32LittleEndian(b.Slice(off, 4)) : BinaryPrimitives.ReadUInt32BigEndian(b.Slice(off, 4));

    private static uint ReadScalarInt(ReadOnlySpan<byte> b, ushort type, int valOff, bool le)
        => type == 3 ? ReadU16(b, valOff, le) : ReadU32(b, valOff, le);

    private static string? ReadAscii(ReadOnlySpan<byte> tiff, ushort type, uint count, int valOff)
    {
        if (type != 2 || count == 0 || count > 256) return null;
        int start = count <= 4 ? valOff : (int)ReadU32(tiff, valOff, tiff[0] == 'I');
        if (start < 0 || start + (int)count > tiff.Length) return null;
        return Encoding.UTF8.GetString(tiff.Slice(start, (int)count)).TrimEnd('\0', ' ');
    }

    private static double? ReadRational(ReadOnlySpan<byte> tiff, int valOff, bool le)
    {
        int start = (int)ReadU32(tiff, valOff, le);
        if (start < 0 || start + 8 > tiff.Length) return null;
        uint num = ReadU32(tiff, start, le);
        uint den = ReadU32(tiff, start + 4, le);
        return den == 0 ? null : (double)num / den;
    }

    private static double? ReadGpsCoord(ReadOnlySpan<byte> tiff, int valOff, bool le)
    {
        int start = (int)ReadU32(tiff, valOff, le);
        if (start < 0 || start + 24 > tiff.Length) return null;
        var deg = ReadRationalAt(tiff, start, le);
        var min = ReadRationalAt(tiff, start + 8, le);
        var sec = ReadRationalAt(tiff, start + 16, le);
        if (deg is null || min is null || sec is null) return null;
        return deg.Value + min.Value / 60.0 + sec.Value / 3600.0;
    }

    private static double? ReadRationalAt(ReadOnlySpan<byte> tiff, int start, bool le)
    {
        uint num = ReadU32(tiff, start, le);
        uint den = ReadU32(tiff, start + 4, le);
        return den == 0 ? null : (double)num / den;
    }

    private static DateTimeOffset? ParseExifDate(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw) || raw.Length < 19) return null;
        return DateTimeOffset.TryParseExact(
            raw[..19],
            "yyyy:MM:dd HH:mm:ss",
            CultureInfo.InvariantCulture,
            DateTimeStyles.AssumeLocal,
            out var dt) ? dt : null;
    }
}
