import UIKit
import ImageIO
import AVFoundation

/// Strict size-bounded HTTP fetcher that rejects oversized HTTP 200 responses before buffering them in memory.
private final class BoundedFetch: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let limit: Int
    private var data = Data()
    private var completion: CheckedContinuation<Data, Error>?
    private var task: URLSessionDataTask?
    private let lock = NSLock()
    private var cancelled = false

    init(limit: Int) { self.limit = limit }

    private func cancel() {
        lock.lock()
        cancelled = true
        task?.cancel()
        lock.unlock()
    }

    func fetch(_ url: URL, token: String = "", prefix: Bool) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                lock.lock()
                defer { lock.unlock() }
                if cancelled { c.resume(throwing: CancellationError()); return }
                completion = c
                let config = URLSessionConfiguration.ephemeral
                config.urlCache = nil
                config.timeoutIntervalForResource = prefix ? 15 : 90
                let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
                var request = URLRequest(url: url)
                if !token.isEmpty { request.setValue(token, forHTTPHeaderField: "Authorization") }
                if prefix { request.setValue("bytes=0-\(limit - 1)", forHTTPHeaderField: "Range") }
                task = session.dataTask(with: request)
                task?.resume()
                session.finishTasksAndInvalidate()
            }
        } onCancel: { self.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let r = response as? HTTPURLResponse, [200, 206].contains(r.statusCode),
              r.expectedContentLength <= Int64(limit),
              r.statusCode != 206 || r.value(forHTTPHeaderField: "Content-Range")?.lowercased().hasPrefix("bytes 0-") == true
        else { completionHandler(.cancel); return }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        if chunk.count > limit - data.count { dataTask.cancel() } else { data.append(chunk) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { completion?.resume(throwing: error) }
        else { completion?.resume(returning: data) }
        completion = nil
    }
}

/// Memory-budgeted thumbnail, video frame, full-res image & 96 KiB Range EXIF loader.
actor Images {
    static let shared = Images()

    private let cache = NSCache<NSString, UIImage>()
    private enum Lane: Hashable {
        case preview, thumbnail, video, metadata, header(String), tile(String)
        var capacity: Int { self == .thumbnail ? 2 : 1 }
    }
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }
    private var active: [Lane: Int] = [:]
    private var queues: [Lane: [Waiter]] = [:]
    private let headers = NSCache<NSString, NSData>()
    private let headerLimit = 96 * 1024

    // Waiters sleep until admitted. Independent lanes reserve capacity for a tap
    // even during rapid scrolling. Per-file lanes recheck memory after a handoff.
    private func acquire(_ lane: Lane) async throws {
        try Task.checkCancellation()
        if active[lane, default: 0] < lane.capacity {
            active[lane, default: 0] += 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                queues[lane, default: []].append(Waiter(id: id, continuation: c))
            }
        } onCancel: {
            Task { await self.cancelWait(lane, id) }
        }
    }

    private func cancelWait(_ lane: Lane, _ id: UUID) {
        guard let n = queues[lane]?.firstIndex(where: { $0.id == id }) else { return }
        let waiter = queues[lane]!.remove(at: n)
        if queues[lane]?.isEmpty == true { queues[lane] = nil }
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func release(_ lane: Lane) {
        if queues[lane]?.isEmpty == false {
            let next = queues[lane]!.removeFirst()
            if queues[lane]?.isEmpty == true { queues[lane] = nil }
            next.continuation.resume()
        } else {
            let remaining = (active[lane] ?? 1) - 1
            active[lane] = remaining > 0 ? remaining : nil
        }
    }

    private func headerKey(_ item: Entry, _ drive: Drive) -> String {
        diskKey(for: item, siteID: drive.siteID) + "|" + item.proxy(drive.base).absoluteString
    }

    private func rememberHeader(_ data: Data, item: Entry, key: String) {
        guard !data.isEmpty, !(item.modified ?? "").isEmpty || !(item.sign ?? "").isEmpty else { return }
        let bytes = NSData(data: Data(data.prefix(headerLimit)))
        headers.setObject(bytes, forKey: key as NSString, cost: bytes.length)
    }

    private func header(_ item: Entry, _ drive: Drive) async throws -> Data {
        let key = headerKey(item, drive)
        try await acquire(.header(key))
        defer { release(.header(key)) }
        try Task.checkCancellation()
        if let hit = headers.object(forKey: key as NSString) { return hit as Data }
        let data = try await BoundedFetch(limit: headerLimit).fetch(item.proxy(drive.base), token: drive.token, prefix: true)
        try Task.checkCancellation()
        rememberHeader(data, item: item, key: key)
        return data
    }

    private func original(_ item: Entry, _ drive: Drive, limit: Int) async throws -> Data {
        let key = headerKey(item, drive)
        if let hit = headers.object(forKey: key as NSString), Int64(hit.length) == item.size { return hit as Data }
        let data = try await BoundedFetch(limit: limit).fetch(item.proxy(drive.base), token: drive.token, prefix: false)
        try Task.checkCancellation()
        rememberHeader(data, item: item, key: key)
        return data
    }

    private var failedUntil: [String: Date] = [:]

    init() {
        cache.totalCostLimit = 24 * 1024 * 1024
        cache.countLimit = 120
        headers.countLimit = 64
        headers.totalCostLimit = 2 * 1024 * 1024
    }

    func clear() {
        cache.removeAllObjects()
        headers.removeAllObjects()
        failedUntil.removeAll()
    }

    private func diskKey(for item: Entry, siteID: String) -> String {
        "\(siteID)|\(item.id)|\(item.size)|\(item.modified ?? "")"
    }

    func loadThumb(_ item: Entry, drive: Drive, allowFull: Bool, budgetMB: Int = 256) async throws -> UIImage {
        let key = diskKey(for: item, siteID: drive.siteID)
        if let mem = cache.object(forKey: key as NSString) { return mem }

        try await acquire(.tile(key))
        defer { release(.tile(key)) }
        try Task.checkCancellation()
        if let mem = cache.object(forKey: key as NSString) { return mem }
        if let until = failedUntil[key], until > Date() {
            throw DriveError("缩略图暂时不可用")
        }

        if let diskData = await MobileDatabase.shared.loadThumbData(forKey: key),
           let diskImg = UIImage(data: diskData) {
            storeInMemory(diskImg, key: key)
            return diskImg
        }

        if item.video {
            do {
                return try await loadVideoThumb(item, drive: drive, cacheKey: key, budgetMB: budgetMB)
            } catch {
                if !Task.isCancelled { failedUntil[key] = Date().addingTimeInterval(90) }
                throw error
            }
        }

        try await acquire(.thumbnail)
        defer { release(.thumbnail) }
        try Task.checkCancellation()

        // 1. Server-provided thumbnail (same origin /d/ path)
        if let url = item.thumbnail(drive.base),
           let data = try? await BoundedFetch(limit: 256 * 1024).fetch(url, token: drive.token, prefix: false),
           let img = decode(data, large: false, whole: true) {
            await persistThumb(img, key: key, budgetMB: budgetMB)
            return img
        }

        guard item.photo else { throw DriveError("不支持该文件类型的缩略图") }
        try Task.checkCancellation()

        // 2. 96 KiB HTTP Range EXIF embedded thumbnail
        let headerData = try? await header(item, drive)
        try Task.checkCancellation()

        var image = headerData.flatMap { decode($0, large: false, whole: Int64($0.count) == item.size) }

        // 3. Optional full-image downsample for PNG/HEIC without embedded EXIF thumb (<= 12 MiB)
        let fallbackLimit = ["heic", "heif"].contains(item.ext) ? 24 * 1024 * 1024 : 12 * 1024 * 1024
        if image == nil, allowFull, item.size > headerLimit, item.size <= fallbackLimit {
            let body = try await original(item, drive, limit: fallbackLimit)
            try Task.checkCancellation()
            image = decode(body, large: false, whole: true)
        }

        guard let result = image else { throw DriveError("无法生成缩略图") }
        await persistThumb(result, key: key, budgetMB: budgetMB)
        return result
    }

    private func loadVideoThumb(_ item: Entry, drive: Drive, cacheKey: String, budgetMB: Int) async throws -> UIImage {
        try await acquire(.video)
        defer { release(.video) }
        try Task.checkCancellation()

        // Try OpenList server thumb first if available
        if let url = item.thumbnail(drive.base),
           let data = try? await BoundedFetch(limit: 256 * 1024).fetch(url, token: drive.token, prefix: false),
           let img = decode(data, large: false, whole: true) {
            await persistThumb(img, key: cacheKey, budgetMB: budgetMB)
            return img
        }

        let streamURL = item.proxy(drive.base)
        var options: [String: Any] = [:]
        if !drive.token.isEmpty {
            options["AVURLAssetHTTPHeaderFieldsKey"] = ["Authorization": drive.token]
        }
        let asset = AVURLAsset(url: streamURL, options: options)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 420, height: 420)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 2, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)

        let cgImage: CGImage = try await withCheckedThrowingContinuation { cont in
            let times = [
                NSValue(time: CMTime(seconds: 1.0, preferredTimescale: 600)),
                NSValue(time: CMTime(seconds: 0.0, preferredTimescale: 600))
            ]
            let lock = NSLock()
            var finished = false
            var remaining = times.count
            generator.generateCGImagesAsynchronously(forTimes: times) { _, cg, _, result, err in
                lock.lock()
                defer { lock.unlock() }
                guard !finished else { return }
                if result == .succeeded, let cg {
                    finished = true
                    generator.cancelAllCGImageGeneration()
                    cont.resume(returning: cg)
                } else {
                    remaining -= 1
                    if remaining <= 0 {
                        finished = true
                        cont.resume(throwing: err ?? DriveError("无法提取视频缩略图"))
                    }
                }
            }
            // Failsafe timeout so hanging streams never stall the thumbnail queue
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10) {
                lock.lock()
                defer { lock.unlock() }
                if !finished {
                    finished = true
                    generator.cancelAllCGImageGeneration()
                    cont.resume(throwing: DriveError("提取视频缩略图超时"))
                }
            }
        }

        let img = UIImage(cgImage: cgImage)
        await persistThumb(img, key: cacheKey, budgetMB: budgetMB)
        return img
    }

    /// Loads high-resolution original (capped at 48 MiB, downsampled to max 2800px, NEVER persisted to disk).
    func loadFullImage(_ item: Entry, drive: Drive) async throws -> UIImage {
        try await acquire(.preview)
        defer { release(.preview) }
        try Task.checkCancellation()

        let data = try await original(item, drive, limit: 48 * 1024 * 1024)
        try Task.checkCancellation()
        guard let img = decode(data, large: true, whole: true) else {
            throw DriveError("无法解码图片，或原图体积超过 48 MiB 上限")
        }
        return img
    }

    /// Extracts full EXIF & GPS metadata from only the first 96 KiB HTTP Range of an image.
    func fetchExif(_ item: Entry, drive: Drive) async -> ExifInfo? {
        guard item.photo else { return nil }
        do { try await acquire(.metadata) } catch { return nil }
        defer { release(.metadata) }
        guard let data = try? await header(item, drive), !Task.isCancelled else { return nil }
        return Self.parseExif(from: data)
    }

    private func storeInMemory(_ img: UIImage, key: String) {
        let cost = max(1, Int(img.size.width * img.size.height * img.scale * img.scale) * 4)
        cache.setObject(img, forKey: key as NSString, cost: cost)
    }

    private func persistThumb(_ img: UIImage, key: String, budgetMB: Int) async {
        storeInMemory(img, key: key)
        if let jpeg = img.jpegData(compressionQuality: 0.78) {
            let maxBytes = Int64(max(64, budgetMB)) * 1024 * 1024
            await MobileDatabase.shared.saveThumbData(jpeg, forKey: key, maxBudgetBytes: maxBytes)
        }
    }

    private func decode(_ data: Data, large: Bool, whole: Bool) -> UIImage? {
        if let cg = DriveImage.decode(data, edge: large ? 2800 : 380, whole: whole, large: large) {
            return UIImage(cgImage: cg)
        }
        guard whole, let image = UIImage(data: data) else { return nil }
        let edge: CGFloat = large ? 2800 : 380
        return image.preparingThumbnail(of: CGSize(width: edge, height: edge))
    }

    static func parseExif(from data: Data) -> ExifInfo? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
            return nil
        }
        var info = ExifInfo()
        info.width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        info.height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0

        if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            info.cameraMake = tiff[kCGImagePropertyTIFFMake] as? String
            info.cameraModel = tiff[kCGImagePropertyTIFFModel] as? String
            if let dt = tiff[kCGImagePropertyTIFFDateTime] as? String {
                info.takenAt = parseExifDate(dt)
            }
        }

        if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            if let dto = exif[kCGImagePropertyExifDateTimeOriginal] as? String, let d = parseExifDate(dto) {
                info.takenAt = d
            } else if let dtd = exif[kCGImagePropertyExifDateTimeDigitized] as? String, let d = parseExifDate(dtd) {
                info.takenAt = d
            }
            info.lensModel = exif[kCGImagePropertyExifLensModel] as? String
            if let fl = (exif[kCGImagePropertyExifFocalLength] as? NSNumber)?.doubleValue, fl > 0 {
                info.focalLength = String(format: "%.0fmm", fl)
            }
            if let fn = (exif[kCGImagePropertyExifFNumber] as? NSNumber)?.doubleValue, fn > 0 {
                info.aperture = String(format: "f/%.1f", fn)
            }
            if let exp = (exif[kCGImagePropertyExifExposureTime] as? NSNumber)?.doubleValue, exp > 0 {
                if exp < 1.0 {
                    info.shutterSpeed = "1/\(max(1, Int((1.0 / exp).rounded())))s"
                } else {
                    info.shutterSpeed = String(format: "%.1fs", exp)
                }
            }
            if let isos = exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber], let first = isos.first {
                info.iso = first.intValue
            }
        }

        if let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any],
           var lat = (gps[kCGImagePropertyGPSLatitude] as? NSNumber)?.doubleValue,
           var lon = (gps[kCGImagePropertyGPSLongitude] as? NSNumber)?.doubleValue {
            if (gps[kCGImagePropertyGPSLatitudeRef] as? String)?.uppercased() == "S" { lat = -abs(lat) }
            if (gps[kCGImagePropertyGPSLongitudeRef] as? String)?.uppercased() == "W" { lon = -abs(lon) }
            if lat != 0 || lon != 0 {
                info.gpsLatitude = lat
                info.gpsLongitude = lon
            }
        }

        if info.width == 0 && info.takenAt == nil && info.cameraModel == nil && !info.hasGPS {
            return nil
        }
        return info
    }

    private static func parseExifDate(_ raw: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return f.date(from: String(raw.prefix(19)))
    }
}
