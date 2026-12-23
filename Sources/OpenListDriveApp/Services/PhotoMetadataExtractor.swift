import AppKit
import CryptoKit
import Foundation
import ImageIO
import OpenListCore

public struct ExtractedPhotoMetadata: Sendable {
    public let takenAt: Date
    public let width: Int
    public let height: Int
    public let cameraMake: String?
    public let cameraModel: String?
    public let lensModel: String?
    public let focalLength: String?
    public let aperture: String?
    public let iso: Int?
    public let shutterSpeed: String?
    public let gpsLatitude: Double?
    public let gpsLongitude: Double?
    public let savedEmbeddedThumbnail: Bool
}

/// Pure Apple ImageIO EXIF & embedded-thumbnail extractor operating directly on 64KB–128KB HTTP Range headers.
/// Never downloads full 10MB+ images during photo library scanning!
public enum PhotoMetadataExtractor {
    public static let photoExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "tiff", "tif", "bmp", "dng", "cr2", "cr3", "nef", "arw", "raf"
    ]

    public static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "avi", "webm", "mts", "m2ts", "3gp", "ts", "flv", "wmv"
    ]

    public static func classifyExtension(_ fileName: String) -> PhotoMediaType? {
        let ext = (fileName as NSString).pathExtension.lowercased()
        if photoExtensions.contains(ext) { return .photo }
        if videoExtensions.contains(ext) { return .video }
        return nil
    }

    public static func thumbCacheKey(siteID: UUID, remotePath: String, size: Int64) -> String {
        let raw = "\(siteID.uuidString)::\(OpenListPath.normalize(remotePath))::\(size)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    public static func extract(
        fromHeaderData data: Data,
        fileName: String,
        remoteModified: Date?,
        thumbnailSaveURL: URL?
    ) -> ExtractedPhotoMetadata {
        var takenAt: Date?
        var width = 0
        var height = 0
        var make: String?
        var model: String?
        var lens: String?
        var focalLength: String?
        var aperture: String?
        var iso: Int?
        var shutterSpeed: String?
        var gpsLat: Double?
        var gpsLon: Double?
        var savedThumb = false

        if !data.isEmpty, let src = CGImageSourceCreateWithData(data as CFData, nil) {
            if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
                if let w = props[kCGImagePropertyPixelWidth] as? NSNumber { width = w.intValue }
                if let h = props[kCGImagePropertyPixelHeight] as? NSNumber { height = h.intValue }

                if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
                    if let dt = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
                        takenAt = parseExifDate(dt)
                    }
                    if takenAt == nil, let dt = exif[kCGImagePropertyExifDateTimeDigitized] as? String {
                        takenAt = parseExifDate(dt)
                    }
                    if width == 0, let w = exif[kCGImagePropertyExifPixelXDimension] as? NSNumber { width = w.intValue }
                    if height == 0, let h = exif[kCGImagePropertyExifPixelYDimension] as? NSNumber { height = h.intValue }
                    if let l = exif[kCGImagePropertyExifLensModel] as? String, !l.isEmpty { lens = l.trimmingCharacters(in: .whitespacesAndNewlines) }
                    if let f = exif[kCGImagePropertyExifFocalLength] as? NSNumber, f.doubleValue > 0 {
                        focalLength = String(format: "%.0f mm", f.doubleValue)
                    }
                    if let fn = exif[kCGImagePropertyExifFNumber] as? NSNumber, fn.doubleValue > 0 {
                        aperture = String(format: "f/%.1f", fn.doubleValue)
                    }
                    if let isos = exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber], let first = isos.first {
                        iso = first.intValue
                    }
                    if let exp = exif[kCGImagePropertyExifExposureTime] as? NSNumber, exp.doubleValue > 0 {
                        let v = exp.doubleValue
                        if v < 0.5 {
                            shutterSpeed = "1/\(Int(round(1.0 / v))) s"
                        } else {
                            shutterSpeed = String(format: "%.1f s", v)
                        }
                    }
                }

                if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                    if let mk = tiff[kCGImagePropertyTIFFMake] as? String, !mk.isEmpty { make = mk.trimmingCharacters(in: .whitespacesAndNewlines) }
                    if let md = tiff[kCGImagePropertyTIFFModel] as? String, !md.isEmpty { model = md.trimmingCharacters(in: .whitespacesAndNewlines) }
                    if takenAt == nil, let dt = tiff[kCGImagePropertyTIFFDateTime] as? String {
                        takenAt = parseExifDate(dt)
                    }
                }

                if let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any],
                   let latVal = gps[kCGImagePropertyGPSLatitude] as? NSNumber,
                   let lonVal = gps[kCGImagePropertyGPSLongitude] as? NSNumber {
                    var lat = latVal.doubleValue
                    var lon = lonVal.doubleValue
                    if let latRef = gps[kCGImagePropertyGPSLatitudeRef] as? String, latRef.uppercased() == "S" { lat = -abs(lat) }
                    if let lonRef = gps[kCGImagePropertyGPSLongitudeRef] as? String, lonRef.uppercased() == "W" { lon = -abs(lon) }
                    if abs(lat) <= 90 && abs(lon) <= 180 && (lat != 0 || lon != 0) {
                        gpsLat = lat
                        gpsLon = lon
                    }
                }
            }

            // Try extracting an embedded EXIF thumbnail right out of the 64KB header (ZERO extra network transfer!)
            if let saveURL = thumbnailSaveURL, !FileManager.default.fileExists(atPath: saveURL.path) {
                let opts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
                    kCGImageSourceCreateThumbnailFromImageAlways: false,
                    kCGImageSourceThumbnailMaxPixelSize: 360,
                    kCGImageSourceCreateThumbnailWithTransform: true
                ]
                if let cgThumb = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary),
                   saveCGImageAsJPEG(cgThumb, to: saveURL) {
                    savedThumb = true
                }
            }
        }

        let resolvedDate = takenAt
            ?? parseDateFromFilename(fileName)
            ?? remoteModified
            ?? Date()

        return ExtractedPhotoMetadata(
            takenAt: resolvedDate,
            width: width,
            height: height,
            cameraMake: make,
            cameraModel: model,
            lensModel: lens,
            focalLength: focalLength,
            aperture: aperture,
            iso: iso,
            shutterSpeed: shutterSpeed,
            gpsLatitude: gpsLat,
            gpsLongitude: gpsLon,
            savedEmbeddedThumbnail: savedThumb
        )
    }

    public static func saveDownscaledJPEG(fromImageData data: Data, maxPixelSize: Int = 360, to url: URL) -> Bool {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return false }
        return saveCGImageAsJPEG(cg, to: url)
    }

    public static func saveCGImageAsJPEG(_ cgImage: CGImage, to url: URL) -> Bool {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.78]) else {
            return false
        }
        do {
            try jpeg.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    public static func parseExifDate(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("0000") else { return nil }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = .current
        for pattern in ["yyyy:MM:dd HH:mm:ss", "yyyy-MM-dd HH:mm:ss", "yyyy:MM:dd HH:mm:ssXXXXX"] {
            fmt.dateFormat = pattern
            if let d = fmt.date(from: trimmed) { return d }
        }
        return nil
    }

    /// Parses capture timestamps from common Synology/iPhone/Android/WeChat/Camera filenames when EXIF is absent.
    public static func parseDateFromFilename(_ name: String) -> Date? {
        let stem = (name as NSString).deletingPathExtension

        // 1. WeChat / Unix ms timestamp (`mmexport1718700000000`, `wx_camera_1718700000000`)
        if let regex = try? NSRegularExpression(pattern: #"(?:^|[^0-9])(1[5-9][0-9]{11})(?:[^0-9]|$)"#),
           let m = regex.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)),
           let r = Range(m.range(at: 1), in: stem),
           let ms = Double(stem[r]) {
            let d = Date(timeIntervalSince1970: ms / 1000.0)
            if d.timeIntervalSince1970 > 1_262_304_000 && d < Date().addingTimeInterval(86400 * 365) {
                return d
            }
        }

        // 2. YYYY[-_.]?MM[-_.]?DD[ T_-]?HH[-_.]?MM[-_.]?SS
        if let regex = try? NSRegularExpression(pattern: #"(20[0-3][0-9]|199[0-9])[-_.]?(0[1-9]|1[0-2])[-_.]?(0[1-9]|[12][0-9]|3[01])(?:[ T_.-]+([01][0-9]|2[0-3])[-_.]?([0-5][0-9])[-_.]?([0-5][0-9]))?"#),
           let m = regex.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)) {
            func intAt(_ idx: Int) -> Int? {
                guard idx < m.numberOfRanges, let r = Range(m.range(at: idx), in: stem) else { return nil }
                return Int(stem[r])
            }
            if let y = intAt(1), let mo = intAt(2), let da = intAt(3) {
                var comps = DateComponents()
                comps.year = y
                comps.month = mo
                comps.day = da
                comps.hour = intAt(4) ?? 12
                comps.minute = intAt(5) ?? 0
                comps.second = intAt(6) ?? 0
                if let d = Calendar.current.date(from: comps) {
                    return d
                }
            }
        }
        return nil
    }
}
