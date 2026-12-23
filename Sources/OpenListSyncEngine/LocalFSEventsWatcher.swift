import CoreServices
import Foundation

/// Native macOS FSEvents watcher for standalone local directory sync tasks.
/// Debounces bursts of file edits before notifying the SyncEngine.
public final class LocalFSEventsWatcher: @unchecked Sendable {
    public let watchedPath: String
    private let onPathsChanged: @Sendable ([String]) -> Void
    private var streamRef: FSEventStreamRef?
    private let queue = DispatchQueue(label: "io.openlistdrive.fsevents", qos: .utility)

    public init(path: String, onPathsChanged: @escaping @Sendable ([String]) -> Void) {
        self.watchedPath = path
        self.onPathsChanged = onPathsChanged
    }

    deinit {
        stop()
    }

    public func start() {
        stop()
        let pathsToWatch = [watchedPath] as CFArray
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, clientCallBackInfo, numEvents, eventPaths, _, _ in
            guard let info = clientCallBackInfo else { return }
            let watcher = Unmanaged<LocalFSEventsWatcher>.fromOpaque(info).takeUnretainedValue()
            let cfArray = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
            var paths: [String] = []
            for i in 0..<numEvents {
                if let ptr = CFArrayGetValueAtIndex(cfArray, i) {
                    let str = Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
                    paths.append(str)
                }
            }
            if !paths.isEmpty {
                watcher.onPathsChanged(paths)
            }
        }

        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagFileEvents |
            kFSEventStreamCreateFlagNoDefer
        )

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            pathsToWatch,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.5, // 500ms coalescing latency
            flags
        ) else {
            return
        }

        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
        self.streamRef = stream
    }

    public func stop() {
        guard let stream = streamRef else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.streamRef = nil
    }
}
