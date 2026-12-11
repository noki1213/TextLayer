import CoreServices
import CryptoKit
import Foundation

public enum PDFFinder {
    /// PDFs under the given files and folders, each with the folder it was found from. Hidden files
    /// and folders (build caches, .git) and excluded folders are left out; a file given directly is kept.
    public static func files(in urls: [URL], excluding exclusion: FolderExclusion = FolderExclusion([])) -> [(URL, URL)] {
        var found: [(URL, URL)] = []
        for url in urls {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            if !isDirectory.boolValue {
                found.append((url, url.deletingLastPathComponent()))
                continue
            }
            let enumerator = FileManager.default.enumerator(
                at: url,
                includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            )
            while let item = enumerator?.nextObject() as? URL {
                if (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                    if exclusion.excludes(item, under: url, isFolder: true) { enumerator?.skipDescendants() }
                    continue
                }
                if isPDF(item), !exclusion.excludes(item, under: url) { found.append((item, url)) }
            }
        }
        return found.sorted { $0.0.path < $1.0.path }
    }

    static func isPDF(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "pdf" && !url.lastPathComponent.hasPrefix(".")
    }
}

/// Undoes apply from the backup log.
public enum Restorer {
    public static func restore(_ url: URL, backupDirectory: URL) throws -> String {
        let log = (try? String(contentsOf: backupDirectory.appendingPathComponent("log.tsv"), encoding: .utf8)) ?? ""
        let path = url.standardizedFileURL.path.precomposedStringWithCanonicalMapping
        let entries = log.split(separator: "\n").map { $0.split(separator: "\t", omittingEmptySubsequences: false) }
            .filter { $0.count >= 6 }
        let current = try Data(contentsOf: url)
        // A file moved or renamed since apply is found by its original bytes, which start it
        let byPath = entries.last { String($0[1]).precomposedStringWithCanonicalMapping == path }
        let byContent = entries.last { entry in
            guard let size = Int(entry[2]), size > 0, size < current.count else { return false }
            return SHA256.hash(data: current.prefix(size)).map({ String(format: "%02x", $0) }).joined() == String(entry[3])
        }
        guard let entry = byPath ?? byContent else {
            throw PDFParseError("not in the backup log")
        }
        let originalSize = Int(entry[2]) ?? -1
        let digest = String(entry[3])
        let backup = String(entry[4])

        // The update only appended, so the original is the start of the file as long as nothing rewrote it since
        if originalSize > 0, current.count > originalSize,
           SHA256.hash(data: current.prefix(originalSize)).map({ String(format: "%02x", $0) }).joined() == digest {
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(originalSize))
            try handle.close()
            return "cut back to the original \(originalSize) bytes"
        }
        guard !backup.isEmpty, FileManager.default.fileExists(atPath: backup) else {
            throw PDFParseError("file was changed since apply and no backup copy is left; the file is left as it is")
        }
        let original = try Data(contentsOf: URL(fileURLWithPath: backup))
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: original)
        try handle.close()
        return "copied back from \(backup) (changes made after apply are gone)"
    }
}

/// Watches a folder tree with FSEvents and hands PDFs to the processor once they have stopped changing.
public final class FolderWatcher {
    public let folder: URL
    private var settle: TimeInterval
    private var processor: Processor
    private var exclusion: FolderExclusion
    private let stateQueue = DispatchQueue(label: "textlayer.watch.state")
    private let workQueue = DispatchQueue(label: "textlayer.watch.work", qos: .utility)
    private var pending: [String: Date] = [:]
    private var working = false
    private var stream: FSEventStreamRef?
    private var timer: DispatchSourceTimer?
    private var lastPrune = Date.distantPast

    public init(folder: URL, settle: TimeInterval, processor: Processor, exclusion: FolderExclusion = FolderExclusion([])) {
        self.folder = folder.standardizedFileURL
        self.exclusion = exclusion
        self.settle = settle
        self.processor = processor
    }

    public func start() {
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
            let list = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
            watcher.noticed(Array(list.prefix(count)))
        }
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes)
        stream = FSEventStreamCreate(
            nil, callback, &context, [folder.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 2, flags
        )
        guard let stream else {
            log("cannot watch \(folder.path)")
            exit(1)
        }
        FSEventStreamSetDispatchQueue(stream, stateQueue)
        FSEventStreamStart(stream)

        let timer = DispatchSource.makeTimerSource(queue: stateQueue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
        log("watching \(folder.path)")

        // A protected folder (iCloud Drive, Documents) sends no events until the command may read it;
        // reading it once now raises the permission prompt and says in the log whether it is allowed
        workQueue.async { [self] in
            do {
                _ = try FileManager.default.contentsOfDirectory(atPath: folder.path)
                log("can read \(folder.path)")
            } catch {
                log("cannot read \(folder.path): \(error.localizedDescription). Allow this command to read it in System Settings > Privacy & Security")
            }
        }
    }

    /// Uses new settings from the next batch on; a batch being read finishes with the old ones.
    public func update(settle: TimeInterval, processor: Processor, exclusion: FolderExclusion) {
        stateQueue.async { [self] in
            self.settle = settle
            self.exclusion = exclusion
            self.processor = processor
            lastPrune = Date()
            prune(with: processor)
        }
    }

    /// Deletes old backup copies on the work queue, so it never runs alongside a batch
    private func prune(with processor: Processor) {
        workQueue.async { [self] in pruneNow(with: processor) }
    }

    private func pruneNow(with processor: Processor) {
        let result = processor.pruneBackups()
        guard result.deleted > 0 else { return }
        let size = ByteCountFormatter.string(fromByteCount: result.bytes, countStyle: .file)
        log("deleted \(result.deleted) old backup copies (\(size))")
    }

    /// Stops watching. A batch being read still finishes.
    public func stop() {
        stateQueue.sync {
            timer?.cancel()
            timer = nil
            if let stream {
                FSEventStreamStop(stream)
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
            }
            stream = nil
            pending = [:]
        }
        log("stopped watching \(folder.path)")
    }

    private func noticed(_ paths: [String]) {
        for path in paths {
            let url = URL(fileURLWithPath: path)
            guard PDFFinder.isPDF(url) else { continue }
            let relative = path.hasPrefix(folder.path) ? String(path.dropFirst(folder.path.count)) : path
            // Hidden folders hold build caches and git data
            guard !relative.split(separator: "/").contains(where: { $0.hasPrefix(".") }) else { continue }
            guard !exclusion.excludes(url, under: folder) else { continue }
            pending[path] = Date()
        }
    }

    private func tick() {
        guard !working else { return }
        let now = Date()
        if now.timeIntervalSince(lastPrune) >= 3600 {
            lastPrune = now
            prune(with: processor)
        }
        // Files noticed before a folder was excluded are dropped too
        for path in pending.keys where exclusion.excludes(URL(fileURLWithPath: path), under: folder) { pending[path] = nil }
        let ready = pending.filter { path, noticed in
            guard now.timeIntervalSince(noticed) >= settle else { return false }
            let modified = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate]) as? Date
            return modified.map { now.timeIntervalSince($0) >= settle } ?? true
        }.map(\.key).sorted()
        guard !ready.isEmpty else { return }
        for path in ready { pending[path] = nil }
        working = true
        let processor = processor
        // Opening a file can block on a permission prompt, so it happens away from the event queue
        workQueue.async { [self] in
            for path in ready where FileManager.default.fileExists(atPath: path) {
                switch processor.process(URL(fileURLWithPath: path), root: folder) {
                case .skipped: break
                case .updated(let summary): log("done\t\(path)\t\(summary)")
                case .failed(let reason): log("fail\t\(path)\t\(reason)")
                }
            }
            pruneNow(with: processor)
            stateQueue.async { self.working = false }
        }
    }

    public func log(_ message: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        print("\(stamp)\t\(message)")
        fflush(stdout)
    }
}
