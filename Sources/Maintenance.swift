import Foundation
import Darwin
import AppKit

// MARK: - 线程安全日志（支持按大小轮转）

final class Logger {
    static let shared = Logger()

    private let queue = DispatchQueue(label: "local.mac-care.log", qos: .utility)
    private let formatter = ISO8601DateFormatter()
    private let maxBytes: Int64 = 1024 * 1024
    let fileURL: URL

    init() {
        fileURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/MacCare.log")
    }

    func log(_ message: String) {
        let now = Date()
        queue.async {
            let line = "[\(self.formatter.string(from: now))] \(message)\n"
            let fm = FileManager.default
            try? fm.createDirectory(at: self.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)

            if let attributes = try? fm.attributesOfItem(atPath: self.fileURL.path),
               let size = attributes[.size] as? NSNumber, size.int64Value > self.maxBytes {
                let rotated = self.fileURL.appendingPathExtension("1")
                try? fm.removeItem(at: rotated)
                try? fm.moveItem(at: self.fileURL, to: rotated)
            }

            guard let data = line.data(using: .utf8) else { return }
            if fm.fileExists(atPath: self.fileURL.path),
               let handle = try? FileHandle(forWritingTo: self.fileURL) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
                try? handle.close()
            } else {
                try? data.write(to: self.fileURL)
            }
        }
    }
}

// MARK: - 缓存扫描与按应用分组清理

enum CacheScanner {
    static let cacheRoot: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches")

    /// 系统缓存与办公/管控类应用缓存默认跳过，避免破坏其运行状态。
    private static let skippedBundlePrefixes = [
        "com.apple.", "com.legendsec", "QI-ANXIN", "com.qianxin",
        "com.kingsoft", "com.tencent", "com.microsoft", "com.netease"
    ]

    /// 数据库与配置/锁文件不删，避免破坏应用状态。
    static let sensitiveExtensions: Set<String> = [
        "db", "sqlite", "sqlite3", "plist", "wal", "shm", "lock"
    ]

    private static func shouldSkip(_ bundleName: String) -> Bool {
        skippedBundlePrefixes.contains { bundleName.hasPrefix($0) }
    }

    /// 只读扫描，按顶层目录分组并按体积降序排列，不删除任何内容。
    static func scan(olderThanDays days: Int = 7, maxFilesPerBundle: Int = 20_000) -> CacheScanResult {
        let start = Date()
        var result = CacheScanResult()
        result.daysThreshold = days

        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: cacheRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return result }

        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey
        ]

        var groups: [CacheBundleGroup] = []

        for entry in entries {
            let name = entry.lastPathComponent
            if shouldSkip(name) {
                result.skippedBundles.append(name)
                continue
            }
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: entry.path, isDirectory: &isDirectory),
                  isDirectory.boolValue,
                  let enumerator = fm.enumerator(
                    at: entry,
                    includingPropertiesForKeys: Array(keys),
                    options: [.skipsPackageDescendants],
                    errorHandler: { _, _ in true }
                  ) else { continue }

            var bundleFiles: [CacheFile] = []
            var bundleBytes: Int64 = 0
            var checked = 0

            while let item = enumerator.nextObject() as? URL {
                checked += 1
                if checked > maxFilesPerBundle { break }
                result.scannedCount += 1

                guard let values = try? item.resourceValues(forKeys: keys),
                      values.isRegularFile == true,
                      values.isSymbolicLink != true,
                      let modified = values.contentModificationDate,
                      modified < cutoff,
                      let size = values.fileSize,
                      !sensitiveExtensions.contains(item.pathExtension.lowercased()) else { continue }

                let bytes = Int64(size)
                bundleFiles.append(CacheFile(url: item, bytes: bytes, modified: modified))
                bundleBytes += bytes
            }

            if !bundleFiles.isEmpty {
                groups.append(CacheBundleGroup(
                    bundleName: name,
                    files: bundleFiles,
                    totalBytes: bundleBytes
                ))
            }
        }

        result.bundles = groups.sorted { $0.totalBytes > $1.totalBytes }
        result.duration = Date().timeIntervalSince(start)
        result.scanDate = Date()
        return result
    }

    /// 仅删除用户勾选目录中的过期普通文件，按目录汇总写日志，避免数万次 FileHandle I/O 风暴。
    static func clean(bundles: [CacheBundleGroup]) -> CleanResult {
        let fm = FileManager.default
        let prefix = cacheRoot.path + "/"
        var totalRemoved = 0
        var totalReclaimed: Int64 = 0
        var totalFailed = 0

        for group in bundles {
            var groupRemoved = 0
            var groupReclaimed: Int64 = 0
            var groupFailed = 0

            for file in group.files {
                guard file.url.path.hasPrefix(prefix),
                      let values = try? file.url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                      values.isRegularFile == true,
                      values.isSymbolicLink != true else { continue }
                do {
                    try fm.removeItem(at: file.url)
                    groupRemoved += 1
                    groupReclaimed += file.bytes
                } catch {
                    groupFailed += 1
                }
            }

            totalRemoved += groupRemoved
            totalReclaimed += groupReclaimed
            totalFailed += groupFailed

            if groupRemoved > 0 || groupFailed > 0 {
                Logger.shared.log(
                    "清理缓存目录 [\(group.bundleName)]：删除 \(groupRemoved) 项 / 失败 \(groupFailed) 项 / 释放 \(Format.bytes(groupReclaimed))"
                )
            }
        }

        Logger.shared.log(
            "缓存清理汇总：共处理 \(bundles.count) 个目录，删除 \(totalRemoved) 项 / 失败 \(totalFailed) 项 / 释放 \(Format.bytes(totalReclaimed))"
        )
        return CleanResult(
            removed: totalRemoved,
            reclaimedBytes: totalReclaimed,
            failed: totalFailed,
            cleanedBundleCount: bundles.count
        )
    }
}

// MARK: - 深度安全清理（旧日志 / 开发缓存 / 废纸篓，均严格白名单限制）

enum ExtraCleaner {
    static let logsRoot: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs")

    static let trashRoot: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".Trash")

    private static var allowedDevCacheSpecs: [(id: String, title: String, url: URL)] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            ("xcode-derived", "Xcode DerivedData", home.appendingPathComponent("Library/Developer/Xcode/DerivedData")),
            ("homebrew", "Homebrew 缓存", home.appendingPathComponent("Library/Caches/Homebrew")),
            ("npm", "npm 缓存 (_cacache)", home.appendingPathComponent(".npm/_cacache")),
            ("pip-lib", "pip 缓存 (Library)", home.appendingPathComponent("Library/Caches/pip")),
            ("pip-dot", "pip 缓存 (~/.cache)", home.appendingPathComponent(".cache/pip")),
            ("cocoapods", "CocoaPods 缓存", home.appendingPathComponent("Library/Caches/CocoaPods"))
        ]
    }

    static func scanOldLogs(olderThanDays days: Int = 14) -> (files: [CacheFile], totalBytes: Int64) {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey
        ]
        guard let enumerator = fm.enumerator(
            at: logsRoot,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, _ in true }
        ) else { return ([], 0) }

        var files: [CacheFile] = []
        var totalBytes: Int64 = 0
        var scanned = 0
        while let item = enumerator.nextObject() as? URL {
            scanned += 1
            if scanned > 30_000 { break }
            let name = item.lastPathComponent
            if name.hasPrefix("MacCare.log") { continue }
            guard let values = try? item.resourceValues(forKeys: keys),
                  values.isRegularFile == true,
                  values.isSymbolicLink != true,
                  let modified = values.contentModificationDate,
                  modified < cutoff,
                  let size = values.fileSize,
                  !CacheScanner.sensitiveExtensions.contains(item.pathExtension.lowercased()) else { continue }
            let bytes = Int64(size)
            files.append(CacheFile(url: item, bytes: bytes, modified: modified))
            totalBytes += bytes
        }
        return (files, totalBytes)
    }

    static func scanDevCaches() -> [CleanupItem] {
        let fm = FileManager.default
        var results: [CleanupItem] = []
        for spec in allowedDevCacheSpecs {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: spec.url.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let stats = measureDirectory(spec.url)
            if stats.bytes > 0 || stats.count > 0 {
                results.append(CleanupItem(
                    id: spec.id,
                    title: spec.title,
                    path: spec.url.path,
                    itemCount: stats.count,
                    totalBytes: stats.bytes
                ))
            }
        }
        return results.sorted { $0.totalBytes > $1.totalBytes }
    }

    static func scanTrash() -> (count: Int, bytes: Int64) {
        let fm = FileManager.default
        guard let topEntries = try? fm.contentsOfDirectory(
            at: trashRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
            options: []
        ) else { return (0, 0) }
        var totalBytes: Int64 = 0
        for entry in topEntries {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: entry.path, isDirectory: &isDir), isDir.boolValue {
                totalBytes += measureDirectory(entry).bytes
            } else if let size = try? entry.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                totalBytes += Int64(size)
            }
        }
        return (topEntries.count, totalBytes)
    }

    static func scanAll(olderThanDays days: Int = 14) -> ExtraCleanupScanResult {
        let logs = scanOldLogs(olderThanDays: days)
        let devs = scanDevCaches()
        let trash = scanTrash()
        return ExtraCleanupScanResult(
            oldLogFiles: logs.files,
            oldLogsBytes: logs.totalBytes,
            devCaches: devs,
            trashItemCount: trash.count,
            trashBytes: trash.bytes,
            scannedAt: Date()
        )
    }

    static func cleanOldLogs(_ files: [CacheFile]) -> CleanResult {
        let fm = FileManager.default
        let prefix = logsRoot.path + "/"
        var removed = 0
        var reclaimed: Int64 = 0
        var failed = 0
        for file in files {
            guard file.url.path.hasPrefix(prefix),
                  !file.url.lastPathComponent.hasPrefix("MacCare.log"),
                  let values = try? file.url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true,
                  values.isSymbolicLink != true else { continue }
            do {
                try fm.removeItem(at: file.url)
                removed += 1
                reclaimed += file.bytes
            } catch {
                failed += 1
            }
        }
        Logger.shared.log("清理过期日志：删除 \(removed) 项 / 失败 \(failed) 项 / 释放 \(Format.bytes(reclaimed))")
        return CleanResult(removed: removed, reclaimedBytes: reclaimed, failed: failed, cleanedBundleCount: 1)
    }

    static func cleanDevCacheDirs(_ paths: [String]) -> CleanResult {
        let allowedPaths = Set(allowedDevCacheSpecs.map { $0.url.path })
        let fm = FileManager.default
        var removed = 0
        var reclaimed: Int64 = 0
        var failed = 0
        var cleanedCount = 0

        for path in paths where allowedPaths.contains(path) {
            let dirURL = URL(fileURLWithPath: path)
            let before = measureDirectory(dirURL)
            guard let children = try? fm.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: nil, options: []) else {
                continue
            }
            var dirRemoved = 0
            var dirFailed = 0
            for child in children {
                do {
                    try fm.removeItem(at: child)
                    dirRemoved += 1
                } catch {
                    dirFailed += 1
                }
            }
            let after = measureDirectory(dirURL)
            let freed = max(0, before.bytes - after.bytes)
            removed += dirRemoved
            failed += dirFailed
            reclaimed += freed
            cleanedCount += 1
            Logger.shared.log("清理开发缓存 [\(dirURL.lastPathComponent)]：删除 \(dirRemoved) 项 / 释放 \(Format.bytes(freed))")
        }

        return CleanResult(removed: removed, reclaimedBytes: reclaimed, failed: failed, cleanedBundleCount: cleanedCount)
    }

    static func emptyTrash() -> CleanResult {
        let fm = FileManager.default
        let before = scanTrash()
        guard let children = try? fm.contentsOfDirectory(at: trashRoot, includingPropertiesForKeys: nil, options: []) else {
            return CleanResult(removed: 0, reclaimedBytes: 0, failed: 0, cleanedBundleCount: 0)
        }
        var removed = 0
        var failed = 0
        for child in children {
            guard child.path.hasPrefix(trashRoot.path + "/") else { continue }
            do {
                try fm.removeItem(at: child)
                removed += 1
            } catch {
                failed += 1
            }
        }
        let after = scanTrash()
        let reclaimed = max(0, before.bytes - after.bytes)
        Logger.shared.log("清倒废纸篓：删除 \(removed) 项 / 失败 \(failed) 项 / 释放 \(Format.bytes(reclaimed))")
        return CleanResult(removed: removed, reclaimedBytes: reclaimed, failed: failed, cleanedBundleCount: 1)
    }

    private static func measureDirectory(_ url: URL, maxEntries: Int = 40_000) -> (count: Int, bytes: Int64) {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: Array(keys),
            options: [],
            errorHandler: { _, _ in true }
        ) else { return (0, 0) }
        var count = 0
        var bytes: Int64 = 0
        var visited = 0
        while let item = enumerator.nextObject() as? URL {
            visited += 1
            if visited > maxEntries { break }
            guard let values = try? item.resourceValues(forKeys: keys),
                  values.isRegularFile == true,
                  values.isSymbolicLink != true else { continue }
            count += 1
            bytes += Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
        }
        return (count, bytes)
    }
}

// MARK: - 用户级 LaunchAgents 启停控制

enum LaunchAgentControl {
    private static let agentsDirPath: String = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents").path + "/"

    static func setEnabled(_ item: LaunchAgentItem, enabled: Bool) -> (text: String, ok: Bool) {
        guard item.plistPath.hasPrefix(agentsDirPath),
              item.plistPath.hasSuffix(".plist"),
              FileManager.default.fileExists(atPath: item.plistPath),
              !item.label.isEmpty else {
            return ("路径或标签无效，仅支持管理 ~/Library/LaunchAgents 下的配置", false)
        }

        let domain = "gui/\(getuid())"
        let serviceTarget = "\(domain)/\(item.label)"

        if enabled {
            let enableRes = Command.run("/bin/launchctl", ["enable", serviceTarget], timeout: 5)
            let bootRes = Command.run("/bin/launchctl", ["bootstrap", domain, item.plistPath], timeout: 5)
            if bootRes.succeeded || enableRes.succeeded {
                Logger.shared.log("启用 LaunchAgent：\(item.label)")
                return ("已启用并尝试加载 \(item.label)", true)
            }
            return ("启用失败：\(bootRes.output.trimmingCharacters(in: .whitespacesAndNewlines))", false)
        } else {
            _ = Command.run("/bin/launchctl", ["bootout", domain, item.plistPath], timeout: 5)
            let disableRes = Command.run("/bin/launchctl", ["disable", serviceTarget], timeout: 5)
            if disableRes.succeeded {
                Logger.shared.log("禁用 LaunchAgent：\(item.label)")
                return ("已停用 \(item.label)（保留配置文件，可随时恢复）", true)
            }
            return ("停用失败：\(disableRes.output.trimmingCharacters(in: .whitespacesAndNewlines))", false)
        }
    }
}

// MARK: - 维护动作、分级强杀与卡死急救

enum Maintenance {
    static func flushDNS() -> (text: String, ok: Bool) {
        let local = Command.run("/usr/bin/dscacheutil", ["-flushcache"], timeout: 5)
        let responder = Command.run("/usr/bin/killall", ["-HUP", "mDNSResponder"], timeout: 5)
        if responder.succeeded {
            return ("DNS 缓存已完整刷新", true)
        }
        return ("已刷新本地解析缓存（mDNSResponder 需管理员权限，未重启）", local.succeeded)
    }

    static func restartCacheServices() -> String {
        let user = NSUserName()
        let prefs = Command.run("/usr/bin/killall", ["-u", user, "cfprefsd"], timeout: 5)
        let lists = Command.run("/usr/bin/killall", ["-u", user, "sharedfilelistd"], timeout: 5)
        return "cfprefsd \(prefs.succeeded ? "已重启" : "未运行/无权限")，sharedfilelistd \(lists.succeeded ? "已重启" : "未运行/无权限")"
    }

    static func refreshDesktop() -> String {
        let finder = Command.run("/usr/bin/killall", ["Finder"], timeout: 5)
        let dock = Command.run("/usr/bin/killall", ["Dock"], timeout: 5)
        return "Finder \(finder.succeeded ? "已重启" : "未响应")，Dock \(dock.succeeded ? "已重启" : "未响应")"
    }

    static func isProcessAlive(pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if Darwin.kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    /// 优先通过 NSRunningApplication 优雅退出 GUI 应用；后台或系统组件使用原生 Darwin.kill，无子进程开销。
    static func terminate(pid: Int32, isRegularApp: Bool = false, force: Bool = false) -> (text: String, ok: Bool) {
        guard pid > 1, pid != getpid() else {
            return ("已拒绝：不可结束系统关键进程或自身进程", false)
        }

        if isRegularApp, let app = NSRunningApplication(processIdentifier: pid) {
            let triggered = force ? app.forceTerminate() : app.terminate()
            if triggered {
                return (force ? "已发送强制结束指令" : "已发送优雅退出指令", true)
            }
        }

        let signal: Int32 = force ? SIGKILL : SIGTERM
        if Darwin.kill(pid, signal) == 0 {
            return (force ? "已强制结束（SIGKILL）" : "已发送终止信号（SIGTERM）", true)
        }

        let err = errno
        if err == ESRCH {
            return ("进程已退出", true)
        }
        let reason = String(cString: strerror(err))
        return ("失败：\(reason)", false)
    }

    /// 管理员授权强杀高权限系统进程（仅拼接经过校验的整型 PID，绝不注入任意字符串）。
    static func terminatePrivileged(pid: Int32, force: Bool = true) -> (text: String, ok: Bool) {
        guard pid > 1, pid != getpid() else {
            return ("已拒绝：不可结束系统关键进程或自身进程", false)
        }
        return runPrivilegedKill(pids: [pid], force: force)
    }

    private static func runPrivilegedKill(pids: [Int32], force: Bool) -> (text: String, ok: Bool) {
        let validPIDs = pids.filter { $0 > 1 && $0 != getpid() }
        guard !validPIDs.isEmpty else {
            return ("已拒绝：无合法目标 PID", false)
        }
        let sig = force ? "-9" : "-15"
        let pidList = validPIDs.map(String.init).joined(separator: " ")
        let shellCmd = "/bin/kill \(sig) \(pidList)"
        let script = "do shell script \"\(shellCmd)\" with administrator privileges"
        let res = Command.run("/usr/bin/osascript", ["-e", script], timeout: 60)
        if res.succeeded {
            return (force ? "已通过管理员授权强制结束（SIGKILL）" : "已通过管理员授权发送终止信号", true)
        }
        if res.output.contains("User canceled") || res.output.contains("-128") {
            return ("已取消管理员授权", false)
        }
        let msg = res.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return ("管理员授权执行失败：\(msg.isEmpty ? "状态码 \(res.status)" : msg)", false)
    }

    /// BFS 查找某进程的所有后代 PID（防环路，返回自底向上的顺序，不含 <= 1 与自身）。
    static func descendantPIDs(of rootPID: Int32, in allProcesses: [ProcessItem]) -> [Int32] {
        guard rootPID > 1 else { return [] }
        var childrenMap: [Int32: [Int32]] = [:]
        for p in allProcesses where p.pid > 1 && p.pid != getpid() {
            childrenMap[p.ppid, default: []].append(p.pid)
        }

        var layers: [[Int32]] = []
        var visited: Set<Int32> = [rootPID]
        var frontier: [Int32] = childrenMap[rootPID] ?? []

        while !frontier.isEmpty {
            var currentLayer: [Int32] = []
            var nextFrontier: [Int32] = []
            for pid in frontier where !visited.contains(pid) && pid > 1 && pid != getpid() {
                visited.insert(pid)
                currentLayer.append(pid)
                if let grandchildren = childrenMap[pid] {
                    nextFrontier.append(contentsOf: grandchildren)
                }
            }
            if !currentLayer.isEmpty {
                layers.append(currentLayer)
            }
            frontier = nextFrontier
        }

        return layers.reversed().flatMap { $0 }
    }

    /// 结束整个进程树（所有非禁杀后代 + 根进程）。若任一目标需要管理员权限，合并为一次管理员验证。
    static func terminateProcessTree(
        root: ProcessItem,
        allProcesses: [ProcessItem],
        force: Bool
    ) -> (text: String, ok: Bool, killedCount: Int) {
        guard root.terminatePolicy != .forbidden, root.pid > 1, root.pid != getpid() else {
            return ("已拒绝：根进程受系统保护", false, 0)
        }

        let byPID = Dictionary(uniqueKeysWithValues: allProcesses.map { ($0.pid, $0) })
        let descendants = descendantPIDs(of: root.pid, in: allProcesses)
        let orderedPIDs = descendants + [root.pid]
        let targets = orderedPIDs.compactMap { pid -> ProcessItem? in
            if let item = byPID[pid] {
                return item.terminatePolicy == .forbidden ? nil : item
            }
            return pid == root.pid ? root : nil
        }

        let needsAdmin = targets.contains { $0.terminatePolicy == .privilegedSystem }
        if needsAdmin {
            let res = runPrivilegedKill(pids: targets.map(\.pid), force: force)
            return (res.text, res.ok, res.ok ? targets.count : 0)
        }

        var sentCount = 0
        for item in targets {
            let res = terminate(pid: item.pid, isRegularApp: item.kind == .app, force: force)
            if res.ok { sentCount += 1 }
        }
        return (
            "已向进程树共 \(targets.count) 个进程发送\(force ? "强制结束" : "退出")指令",
            sentCount > 0,
            sentCount
        )
    }

    /// 一键重启常见卡死系统组件
    static func runSystemQuickAction(_ kind: SystemQuickAction.Kind, allProcesses: [ProcessItem]) -> (text: String, ok: Bool) {
        switch kind {
        case .finder:
            let res = Command.run("/usr/bin/killall", ["Finder"], timeout: 5)
            return (res.succeeded ? "访达 (Finder) 已重启" : "Finder 未响应或重启失败", res.succeeded)

        case .dock:
            let res = Command.run("/usr/bin/killall", ["Dock"], timeout: 5)
            return (res.succeeded ? "程序坞 (Dock) 已重启" : "Dock 未响应或重启失败", res.succeeded)

        case .menuBar:
            let targets = ["SystemUIServer", "ControlCenter", "NotificationCenter"]
            var restarted: [String] = []
            for t in targets {
                if Command.run("/usr/bin/killall", [t], timeout: 5).succeeded {
                    restarted.append(t)
                }
            }
            return restarted.isEmpty
                ? ("未能重启菜单栏组件", false)
                : ("已重启 \(restarted.joined(separator: "、"))", true)

        case .inputMethods:
            let keywords = ["TextInputMenuAgent", "TextInputSwitcher", "SCIM", "SogouInput", "BaiduInput", "Rime", "Squirrel"]
            let targets = allProcesses.filter { p in
                p.terminatePolicy != .forbidden &&
                p.uid == SystemProbe.currentUID &&
                (p.executablePath.contains("/Input Methods/") || keywords.contains { p.name.contains($0) })
            }
            var killedNames: [String] = []
            for p in targets {
                if Darwin.kill(p.pid, SIGKILL) == 0 {
                    killedNames.append(p.displayName)
                }
            }
            if killedNames.isEmpty {
                for fallback in ["TextInputMenuAgent", "TextInputSwitcher"] {
                    if Command.run("/usr/bin/killall", ["-9", fallback], timeout: 5).succeeded {
                        killedNames.append(fallback)
                    }
                }
            }
            return killedNames.isEmpty
                ? ("未发现需重启的用户级输入法进程", true)
                : ("已重启输入法进程：\(Array(Set(killedNames)).joined(separator: "、"))", true)

        case .icloud:
            let user = NSUserName()
            let bird = Command.run("/usr/bin/killall", ["-u", user, "bird"], timeout: 5)
            let cloudd = Command.run("/usr/bin/killall", ["-u", user, "cloudd"], timeout: 5)
            let ok = bird.succeeded || cloudd.succeeded
            return (ok ? "已重启 iCloud 同步服务（bird / cloudd）" : "iCloud 服务当前未运行或无需重启", ok)

        case .audio:
            return runPrivilegedKillall(daemon: "coreaudiod", title: "音频服务 (coreaudiod)")

        case .bluetooth:
            return runPrivilegedKillall(daemon: "bluetoothd", title: "蓝牙守护进程 (bluetoothd)")

        case .spotlight:
            return runPrivilegedKillall(daemon: "mds_stores", title: "Spotlight 索引 (mds_stores)")
        }
    }

    private static func runPrivilegedKillall(daemon: String, title: String) -> (text: String, ok: Bool) {
        let script = "do shell script \"/usr/bin/killall \(daemon)\" with administrator privileges"
        let res = Command.run("/usr/bin/osascript", ["-e", script], timeout: 60)
        if res.succeeded {
            return ("已重启 \(title)", true)
        }
        if res.output.contains("User canceled") || res.output.contains("-128") {
            return ("已取消 \(title) 重启授权", false)
        }
        return ("\(title) 重启失败（可能当前未运行）", false)
    }

    // MARK: 诊断快照导出

    static func buildDiagnosticReportMarkdown(snapshot: MetricsSnapshot, profile: SystemProfile) -> String {
        var lines: [String] = []
        let nowText = ISO8601DateFormatter().string(from: snapshot.sampledAt)
        lines.append("# Mac Care 系统诊断快照")
        lines.append("")
        lines.append("- **采样时间**: \(nowText)")
        lines.append("- **设备型号**: \(profile.model) · \(profile.chip)")
        lines.append("- **系统版本**: \(profile.osVersion)")
        lines.append("- **运行时间**: \(Format.uptime(snapshot.uptimeSeconds))")
        lines.append("- **CPU 总占用**: \(snapshot.cpu.map { String(format: "%.1f%%", $0) } ?? "未知")")
        lines.append("- **系统负载 (1m/5m/15m)**: \(String(format: "%.2f / %.2f / %.2f", snapshot.loadInfo.load1, snapshot.loadInfo.load5, snapshot.loadInfo.load15))（逻辑核心 \(snapshot.loadInfo.logicalCores) 核，温控：\(snapshot.loadInfo.thermalLabel)）")
        lines.append("- **内存使用**: \(String(format: "%.2f / %.0f GB", snapshot.memoryUsedGB, snapshot.memoryTotalGB))（应用 \(String(format: "%.2f", snapshot.memoryAppGB)) GB · 联动 \(String(format: "%.2f", snapshot.memoryWiredGB)) GB · 压缩 \(String(format: "%.2f", snapshot.memoryCompressedGB)) GB · 交换 \(Format.bytes(snapshot.swapUsedBytes)) · 压力：\(snapshot.memoryPressure.label)）")
        lines.append("- **磁盘可用**: \(snapshot.diskFreeGB >= 0 ? String(format: "%.1f / %.1f GB", snapshot.diskFreeGB, snapshot.diskTotalGB) : "未知")")
        lines.append("")

        if let hint = snapshot.kernelTaskHint {
            lines.append("> **诊断提示**: \(hint)")
            lines.append("")
        }

        lines.append("## 疑似卡死 / 异常进程 (\(snapshot.freezeSuspects.count))")
        if snapshot.freezeSuspects.isEmpty {
            lines.append("当前未发现卡死或严重异常进程。")
        } else {
            lines.append("| PID | 名称 | 分类/权限 | CPU | 内存 | 累计耗时 | 运行时长 | 状态 | 异常原因 | 父进程链 |")
            lines.append("|---:|---|---|---:|---:|---:|---:|---|---|---|")
            for s in snapshot.freezeSuspects {
                let p = s.process
                lines.append("| \(p.pid) | \(p.displayName) | \(p.terminatePolicy.badgeText) | \(p.cpuText) | \(p.memoryText) | \(p.cpuTimeText) | \(p.elapsedText) | \(p.state) | \(s.reasons.joined(separator: "；")) | \(s.parentChainSummary) |")
            }
        }
        lines.append("")

        lines.append("## 子进程扇出排行 (PPID Fan-out >= 5)")
        if snapshot.ppidFanOuts.isEmpty {
            lines.append("未发现异常子进程扇出。")
        } else {
            for item in snapshot.ppidFanOuts {
                let name = item.parent?.displayName ?? "未知父进程"
                lines.append("- **\(name)** (PID \(item.ppid)): \(item.childCount) 个子进程")
            }
        }
        lines.append("")

        lines.append("## CPU 占用 Top 15")
        lines.append("| PID | 名称 | 权限层级 | CPU | 内存 | 状态 | 路径 |")
        lines.append("|---:|---|---|---:|---:|---|---|")
        for p in snapshot.processes.prefix(15) {
            lines.append("| \(p.pid) | \(p.displayName) | \(p.terminatePolicy.badgeText) | \(p.cpuText) | \(p.memoryText) | \(p.state) | `\(p.executablePath)` |")
        }
        lines.append("")

        lines.append("## 内存占用 Top 15")
        lines.append("| PID | 名称 | 权限层级 | 内存 | CPU | 状态 | 路径 |")
        lines.append("|---:|---|---|---:|---:|---|---|")
        for p in snapshot.memoryProcesses.prefix(15) {
            lines.append("| \(p.pid) | \(p.displayName) | \(p.terminatePolicy.badgeText) | \(p.memoryText) | \(p.cpuText) | \(p.state) | `\(p.executablePath)` |")
        }

        return lines.joined(separator: "\n") + "\n"
    }

    static func exportDiagnosticReport(
        snapshot: MetricsSnapshot,
        profile: SystemProfile,
        directory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
    ) -> URL? {
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmmss"
        let filename = "MacCare-诊断报告-\(df.string(from: Date())).md"
        let targetURL = directory.appendingPathComponent(filename)
        let content = buildDiagnosticReportMarkdown(snapshot: snapshot, profile: profile)
        do {
            try content.write(to: targetURL, atomically: true, encoding: .utf8)
            Logger.shared.log("已导出诊断报告：\(targetURL.path)")
            return targetURL
        } catch {
            Logger.shared.log("导出诊断报告失败：\(error.localizedDescription)")
            return nil
        }
    }
}
