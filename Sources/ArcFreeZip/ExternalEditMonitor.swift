import Foundation
import Darwin

/// 外部应用编辑监控。
///
/// 包内文件双击/右键用关联应用打开时，交给应用的是「预览产物」临时文件。
/// 本监控用 FSEvents 盯住产物根目录（外加 1.5 秒定时兜底），一旦某个临时文件的
/// 大小 / 修改时间 / inode 发生变化，就把对应包内条目标记为「已改待写回」，
/// 顶栏保存按钮随即亮起提醒点。
///
/// 为什么不用「应用退出」作为时机：很多编辑器（TextEdit、VS Code 等）保存后仍开着，
/// 等退出才提示太迟；而且原子替换会换 inode，只看文件描述符也会漏。
@MainActor
final class ExternalEditMonitor {
    struct Signature: Equatable {
        let size: Int64
        let mtime: TimeInterval
        let inode: UInt64
    }

    struct WatchedFile {
        let entryPath: String
        let url: URL
        var signature: Signature
    }

    /// 已改动条目的回调（主线程）：(包内路径, 临时文件 URL)。
    var onChange: (@MainActor ([(String, URL)]) -> Void)?

    private var watched: [String: WatchedFile] = [:]
    private let rootURL: URL

    // deinit 里要停流，故显式标记为非隔离（只在主线程创建/销毁，实际无竞态）
    nonisolated(unsafe) private var stream: FSEventStreamRef?
    nonisolated(unsafe) private var streamInfo: UnsafeMutableRawPointer?
    nonisolated(unsafe) private var timer: Timer?

    init(rootURL: URL) {
        self.rootURL = rootURL
    }

    deinit {
        // FSEvents 回调里用的是未持有指针，流必须先停再让对象消失
        if let stream {
            FSEventStreamUnscheduleFromRunLoop(stream, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
        }
        timer?.invalidate()
        if let streamInfo {
            Unmanaged<ExternalEditMonitor>.fromOpaque(streamInfo).release()
        }
    }

    var watchedPaths: Set<String> { Set(watched.keys) }

    func url(for entryPath: String) -> URL? { watched[entryPath]?.url }

    /// 登记一个正在被外部应用编辑的临时文件（重复登记会刷新基线）。
    func watch(entryPath: String, url: URL) {
        guard let signature = Self.signature(of: url) else { return }
        watched[entryPath] = WatchedFile(entryPath: entryPath, url: url, signature: signature)
        startIfNeeded()
    }

    func unwatch(entryPath: String) {
        watched.removeValue(forKey: entryPath)
        stopIfEmpty()
    }

    func unwatchAll() {
        watched.removeAll()
        stop()
    }

    /// 保存成功后以当前磁盘内容为新基线（应用可能还开着，继续盯下一次修改）。
    func rebaseAll() {
        for path in watched.keys {
            guard let url = watched[path]?.url, let signature = Self.signature(of: url) else { continue }
            watched[path]?.signature = signature
        }
    }

    // MARK: - 事件检查

    private func check() {
        var changed: [(String, URL)] = []
        for (path, file) in watched {
            guard let current = Self.signature(of: file.url) else { continue }
            guard current != file.signature else { continue }
            watched[path]?.signature = current
            changed.append((path, file.url))
        }
        guard !changed.isEmpty else { return }
        onChange?(changed)
    }

    private static func signature(of url: URL) -> Signature? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue
        else { return nil }
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        var info = stat()
        let inode = stat(url.path, &info) == 0 ? UInt64(info.st_ino) : 0
        return Signature(size: size, mtime: mtime, inode: inode)
    }

    // MARK: - 流生命周期

    private func startIfNeeded() {
        guard stream == nil, !watched.isEmpty else { return }

        let info = Unmanaged.passRetained(self).toOpaque()
        streamInfo = info
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let monitor = Unmanaged<ExternalEditMonitor>.fromOpaque(info).takeUnretainedValue()
            Task { @MainActor in monitor.check() }
        }
        var context = FSEventStreamContext(
            version: 0, info: info, retain: nil, release: nil, copyDescription: nil
        )
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault, callback, &context,
            [rootURL.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.25,
            flags
        ) else { return }
        stream = created
        FSEventStreamScheduleWithRunLoop(created, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        FSEventStreamStart(created)

        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.check() }
        }
    }

    private func stopIfEmpty() {
        if watched.isEmpty { stop() }
    }

    private func stop() {
        if let stream {
            FSEventStreamUnscheduleFromRunLoop(stream, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            self.stream = nil
        }
        timer?.invalidate()
        timer = nil
        if let streamInfo {
            Unmanaged<ExternalEditMonitor>.fromOpaque(streamInfo).release()
            self.streamInfo = nil
        }
    }
}
