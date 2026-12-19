import Darwin
import Foundation

struct FileStamp: Equatable {
    let device: dev_t
    let inode: ino_t
    let size: Int64
    let seconds: Int
    let nanos: Int
    let change: Int
    let changeNanos: Int

    init?(_ st: stat) {
        guard (st.st_mode & S_IFMT) == S_IFREG, st.st_nlink == 1 else { return nil }
        device = st.st_dev
        inode = st.st_ino
        size = st.st_size
        seconds = st.st_mtimespec.tv_sec
        nanos = st.st_mtimespec.tv_nsec
        change = st.st_ctimespec.tv_sec
        changeNanos = st.st_ctimespec.tv_nsec
    }
    var date: Date { Date(timeIntervalSince1970: Double(seconds) + Double(nanos) / 1e9) }
}

enum SafeFiles {
    #if TESTING
        static let home = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).resolvingSymlinksInPath()
            .appendingPathComponent("fixtures-" + UUID().uuidString)
    #else
        static let home = FileManager.default.homeDirectoryForCurrentUser
    #endif
    static func protected(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        let ext = url.pathExtension.lowercased()
        return [
            "db", "sqlite", "sqlite3", "db3", "plist", "wal", "shm", "lock", "journal", "ldb", "realm", "json", "xml",
            "ini", "yaml", "yml", "conf", "key", "pem", "swift", "py", "js", "ts", "m", "c", "cpp", "h", "md", "txt",
            "docx", "xlsx", "pdf", "pages", "numbers", "keychain", "keychain-db",
        ].contains(ext)
            || ["-wal", "-shm", "-journal", ".lock"].contains { name.hasSuffix($0) }
            || ["current", "lock", "cookies", "preferences", "history", "login data"].contains(name)
            || name.hasPrefix("manifest-") || name.hasPrefix("maccare5.log") || name.hasPrefix("maccare.log")
    }

    struct Scan {
        var files = [CacheFile]()
        var visited = 0
        var incomplete = false
        var bytes: Int64 { files.reduce(0) { $0 + $1.bytes } }
    }
    enum Kind { case cache, logs, trash }
    static func permitted(_ url: URL, _ kind: Kind) -> Bool {
        if kind == .trash { return true }
        guard !protected(url) else { return false }
        if kind == .logs {
            let n = url.lastPathComponent.lowercased()
            return n.hasSuffix(".log") || n.hasSuffix(".log.gz") || n.hasSuffix(".ips") || n.hasSuffix(".crash")
        }
        return true
    }
    static func scan(_ root: URL, kind: Kind, cutoff: Date, limit: Int) -> Scan {
        var result = Scan()
        let root = root.standardizedFileURL
        guard root.resolvingSymlinksInPath().path == root.path else {
            result.incomplete = true
            return result
        }
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .isDirectoryKey,
        ]
        var error = false
        let options: FileManager.DirectoryEnumerationOptions =
            kind == .trash
            ? [.skipsHiddenFiles, .skipsSubdirectoryDescendants] : [.skipsPackageDescendants, .skipsHiddenFiles]
        guard
            let it = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: Array(keys),
                options: options,
                errorHandler: { _, _ in
                    error = true
                    return true
                })
        else {
            result.incomplete = true
            return result
        }
        while let url = it.nextObject() as? URL {
            if result.visited >= limit {
                result.incomplete = true
                break
            }
            result.visited += 1
            guard let v = try? url.resourceValues(forKeys: keys) else {
                error = true
                continue
            }
            if v.isSymbolicLink == true {
                it.skipDescendants()
                continue
            }
            if v.isDirectory == true {
                if ["leveldb", "indexeddb", "databases", "local storage", "session storage", "webstorage", ".git"]
                    .contains(url.lastPathComponent.lowercased())
                {
                    it.skipDescendants()
                }
                continue
            }
            guard v.isRegularFile == true, let modified = v.contentModificationDate,
                modified < cutoff, permitted(url, kind)
            else { continue }
            var st = stat()
            guard lstat(url.path, &st) == 0, let id = FileStamp(st), id.date < cutoff else { continue }
            result.files.append(CacheFile(url: url, bytes: id.size, modified: id.date, identity: id, cutoff: cutoff))
        }
        result.incomplete = result.incomplete || error
        return result
    }

    enum Removal { case removed, skipped, failed }
    // Walk from the home directory without following symlinks. Never delete directories.
    static func remove(_ file: CacheFile, root: URL, kind: Kind) -> Removal {
        let path = file.url.standardizedFileURL.path
        let homePath = home.standardizedFileURL.path + "/"
        let rootPath = root.standardizedFileURL.path + "/"
        guard rootPath.hasPrefix(homePath), path.hasPrefix(rootPath), path == file.url.path,
            permitted(file.url, kind), file.identity.date < file.cutoff, file.modified == file.identity.date,
            file.bytes == file.identity.size
        else { return .skipped }
        let parts = path.dropFirst(homePath.count).split(separator: "/").map(String.init)
        guard let name = parts.last, !parts.contains(".."), !parts.contains(".") else { return .skipped }
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        var fd = open(home.path, flags)
        guard fd >= 0 else { return .failed }
        defer { close(fd) }
        for part in parts.dropLast() {
            let next = openat(fd, part, flags)
            guard next >= 0 else { return .skipped }
            close(fd)
            fd = next
        }
        var st = stat()
        guard fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0, FileStamp(st) == file.identity else { return .skipped }
        return unlinkat(fd, name, 0) == 0 ? .removed : .failed
    }
    static func clean(_ groups: [(URL, [CacheFile])], kind: Kind) -> CleanResult {
        var count = 0
        var skipped = 0
        var failed = 0
        var size: Int64 = 0
        for (root, files) in groups {
            for f in files {
                switch remove(f, root: root, kind: kind) {
                case .removed:
                    count += 1
                    size += f.bytes
                case .skipped: skipped += 1
                case .failed: failed += 1
                }
            }
        }
        let res = CleanResult(
            removed: count, reclaimedBytes: size, failed: failed, cleanedBundleCount: groups.count, skipped: skipped)
        Logger.shared.log("文件清理 · \(res.message)")
        return res
    }
}

enum CacheScanner {
    static let cacheRoot = SafeFiles.home.appendingPathComponent("Library/Caches")
    static func skip(_ name: String) -> Bool {
        let n = name.lowercased()
        return [
            "com.apple.", "com.legendsec", "qi-anxin", "com.qianxin", "com.kingsoft", "com.tencent", "com.microsoft",
            "com.netease",
        ].contains { n.hasPrefix($0) }
            || ["homebrew", "pip", "cocoapods"].contains(n)
    }
    static func scan(olderThanDays days: Int = 7, maxFilesPerBundle: Int = 20_000) -> CacheScanResult {
        let start = Date()
        var r = CacheScanResult()
        r.daysThreshold = days
        let cutoff = start.addingTimeInterval(-Double(max(1, days)) * 86400)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        guard
            let entries = try? FileManager.default.contentsOfDirectory(
                at: cacheRoot, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
        else {
            r.incomplete = true
            return r
        }
        for entry in entries {
            let name = entry.lastPathComponent
            if skip(name) {
                r.skippedBundles.append(name)
                continue
            }
            guard let v = try? entry.resourceValues(forKeys: keys), v.isDirectory == true, v.isSymbolicLink != true
            else { continue }
            let scan = SafeFiles.scan(entry, kind: .cache, cutoff: cutoff, limit: maxFilesPerBundle)
            r.scannedCount += scan.visited
            r.incomplete = r.incomplete || scan.incomplete
            if !scan.files.isEmpty {
                r.bundles.append(CacheBundleGroup(bundleName: name, files: scan.files, totalBytes: scan.bytes))
            }
        }
        r.bundles.sort { $0.totalBytes > $1.totalBytes }
        r.duration = Date().timeIntervalSince(start)
        r.scanDate = Date()
        return r
    }
    static func clean(bundles: [CacheBundleGroup]) -> CleanResult {
        let groups = bundles.compactMap { group -> (URL, [CacheFile])? in
            guard !skip(group.bundleName), !group.bundleName.contains("/"), !group.bundleName.hasPrefix(".") else {
                return nil
            }
            return (cacheRoot.appendingPathComponent(group.bundleName), group.files)
        }
        return SafeFiles.clean(groups, kind: .cache)
    }
}

enum ExtraCleaner {
    static let logsRoot = SafeFiles.home.appendingPathComponent("Library/Logs")
    static let trashRoot = SafeFiles.home.appendingPathComponent(".Trash")
    static var specs: [(String, String)] {
        [
            ("Xcode DerivedData", "Library/Developer/Xcode/DerivedData"),
            ("Homebrew", "Library/Caches/Homebrew"), ("npm", ".npm/_cacache"),
            ("pip", "Library/Caches/pip"), ("pip 用户缓存", ".cache/pip"), ("CocoaPods", "Library/Caches/CocoaPods"),
        ]
    }
    static func scanAll(olderThanDays days: Int = 14) -> ExtraCleanupScanResult {
        let date = Date()
        let cutoff = date.addingTimeInterval(-Double(max(days, 1)) * 86400)
        let logs = SafeFiles.scan(logsRoot, kind: .logs, cutoff: cutoff, limit: 30000)
        let trash = SafeFiles.scan(trashRoot, kind: .trash, cutoff: date, limit: 10000)
        var dev = [CleanupItem]()
        var partial = logs.incomplete || trash.incomplete
        for (title, rel) in specs {
            let url = SafeFiles.home.appendingPathComponent(rel)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let scan = SafeFiles.scan(url, kind: .cache, cutoff: cutoff, limit: 40000)
            partial = partial || scan.incomplete
            if !scan.files.isEmpty {
                dev.append(
                    CleanupItem(
                        files: scan.files, id: rel, title: title, path: url.path, itemCount: scan.files.count,
                        totalBytes: scan.bytes))
            }
        }
        return ExtraCleanupScanResult(
            incomplete: partial, oldLogFiles: logs.files, oldLogsBytes: logs.bytes, devCaches: dev,
            trashFiles: trash.files, trashItemCount: trash.files.count, trashBytes: trash.bytes, scannedAt: date)
    }
    static func cleanDev(_ items: [CleanupItem]) -> CleanResult {
        let valid = Set(specs.map { SafeFiles.home.appendingPathComponent($0.1).path })
        return SafeFiles.clean(
            items.filter { valid.contains($0.path) }.map { (URL(fileURLWithPath: $0.path), $0.files) }, kind: .cache)
    }
}
