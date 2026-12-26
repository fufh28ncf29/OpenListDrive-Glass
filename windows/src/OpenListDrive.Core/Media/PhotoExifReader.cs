using MetadataExtractor;
using MetadataExtractor.Formats.Exif;
using MetadataExtractor.Formats.Jpeg;

namespace OpenListDrive.Core.Media;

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

// Feed only the caller's bounded prefix. Never fetch the entire original to read EXIF.
public static class PhotoExifReader
{
    public static PhotoExifInfo ParseFromHeaderBytes(ReadOnlySpan<byte> data)
    {
        if (data.Length < 8) return new();
        try
        {
            using var stream = new MemoryStream(data.ToArray(), writable: false);
            var dirs = ImageMetadataReader.ReadMetadata(stream);
            var image = dirs.OfType<ExifIfd0Directory>().FirstOrDefault();
            var exif = dirs.OfType<ExifSubIfdDirectory>().FirstOrDefault();
            var jpeg = dirs.OfType<JpegDirectory>().FirstOrDefault();
            var gps = dirs.OfType<GpsDirectory>().FirstOrDefault();
            double? lat = null, lon = null;
            if (gps != null && gps.TryGetGeoLocation(out var location)
                && Math.Abs(location.Latitude) <= 90 && Math.Abs(location.Longitude) <= 180)
            {
                lat = location.Latitude;
                lon = location.Longitude;
            }
            var timestamp = exif?.GetString(ExifDirectoryBase.TagDateTimeOriginal)
                ?? image?.GetString(ExifDirectoryBase.TagDateTime);
            DateTimeOffset? taken = null;
            if (DateTime.TryParseExact(timestamp?.Trim(), "yyyy:MM:dd HH:mm:ss",
                System.Globalization.CultureInfo.InvariantCulture, System.Globalization.DateTimeStyles.None, out var dt))
            {
                var offset = exif?.GetString(0x9011)?.Trim();
                if (offset?.Length == 6 && (offset[0] == '+' || offset[0] == '-')
                    && TimeSpan.TryParseExact(offset[1..], @"hh\:mm", null, out var zone) && zone.TotalHours <= 14)
                    taken = new DateTimeOffset(dt, offset[0] == '-' ? -zone : zone);
                else taken = new DateTimeOffset(dt);
            }
            int? Number(MetadataExtractor.Directory? dir, int tag) =>
                dir != null && dir.TryGetInt32(tag, out var n) ? n : null;
            return new PhotoExifInfo(taken,
                Number(jpeg, JpegDirectory.TagImageWidth) ?? Number(exif, ExifDirectoryBase.TagExifImageWidth) ?? Number(image, 256) ?? 0,
                Number(jpeg, JpegDirectory.TagImageHeight) ?? Number(exif, ExifDirectoryBase.TagExifImageHeight) ?? Number(image, 257) ?? 0,
                image?.GetString(ExifDirectoryBase.TagMake), image?.GetString(ExifDirectoryBase.TagModel),
                exif?.GetString(ExifDirectoryBase.TagLensModel), exif?.GetDescription(ExifDirectoryBase.TagFocalLength),
                exif?.GetDescription(ExifDirectoryBase.TagFNumber), exif?.GetDescription(ExifDirectoryBase.TagExposureTime),
                Number(exif, ExifDirectoryBase.TagIsoEquivalent), lat, lon);
        }
        catch (Exception e) when (e is ImageProcessingException or IOException or MetadataException
            or ArgumentException or FormatException or OverflowException or IndexOutOfRangeException or NotSupportedException)
        {
            return new(); // The remote range may end before the first complete metadata block.
        }
    }
}
