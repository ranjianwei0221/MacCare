import Foundation
import Darwin
import AppKit

// MARK: - 子进程执行（线程安全、参数化、防死锁超时）

struct CommandResult {
    let output: String
    let status: Int32
    let timedOut: Bool
    var succeeded: Bool { !timedOut && status == 0 }
}

enum Command {
    static func run(_ path: String, _ args: [String] = [], timeout: TimeInterval = 5) -> CommandResult {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = args

        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe

        let readHandle = pipe.fileHandleForReading
        let readQueue = DispatchQueue(label: "local.mac-care.cmd-read")
        var buffer = Data()

        readHandle.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            readQueue.sync { buffer.append(chunk) }
        }

        let done = DispatchSemaphore(value: 0)
        task.terminationHandler = { _ in done.signal() }

        do {
            try task.run()
        } catch {
            readHandle.readabilityHandler = nil
            try? readHandle.close()
            return CommandResult(output: "无法启动 \(path): \(error.localizedDescription)", status: -1, timedOut: false)
        }

        var timedOut = false
        if done.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            task.terminate()
            if done.wait(timeout: .now() + 1.0) == .timedOut {
                _ = Darwin.kill(task.processIdentifier, SIGKILL)
                _ = done.wait(timeout: .now() + 0.5)
            }
        }

        // 先停止异步读取回调，再安全排空剩余缓冲（超时情况下不阻塞等待可能被孙进程持有的管道）。
        readHandle.readabilityHandler = nil
        if !timedOut {
            let tail = readHandle.readDataToEndOfFile()
            if !tail.isEmpty {
                readQueue.sync { buffer.append(tail) }
            }
        }
        try? readHandle.close()

        let data = readQueue.sync { buffer }
        let exitCode: Int32 = task.isRunning ? -1 : task.terminationStatus

        return CommandResult(
            output: String(data: data, encoding: .utf8) ?? "",
            status: exitCode,
            timedOut: timedOut
        )
    }
}

// MARK: - CPU 采样（Mach 原生，线程安全）

final class CPUSampler {
    private let lock = NSLock()
    private var previous: (busy: UInt64, total: UInt64)?

    func sample() -> Double? {
        guard let current = ticks() else { return nil }
        lock.lock()
        defer { lock.unlock() }
        let last = previous
        previous = current
        guard let last, current.total > last.total else { return nil }
        let deltaTotal = current.total - last.total
        let deltaBusy = current.busy >= last.busy ? current.busy - last.busy : 0
        return min(100, max(0, Double(deltaBusy) / Double(deltaTotal) * 100))
    }

    private func ticks() -> (busy: UInt64, total: UInt64)? {
        var info = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer -> kern_return_t in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { raw in
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, raw, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let user = UInt64(info.cpu_ticks.0)
        let system = UInt64(info.cpu_ticks.1)
        let idle = UInt64(info.cpu_ticks.2)
        let nice = UInt64(info.cpu_ticks.3)
        return (user + system + nice, user + system + nice + idle)
    }
}

// MARK: - 运行中 GUI 应用元数据

struct RunningAppMeta {
    let localizedName: String
    let bundleIdentifier: String?
    let isRegularApp: Bool
}

// MARK: - 系统指标采集与卡死诊断

enum SystemProbe {
    static let currentUID: UInt32 = getuid()
    static let currentPID: Int32 = getpid()

    static func collect(
        sampler: CPUSampler,
        includeProcesses: Bool,
        runningApps: [Int32: RunningAppMeta] = [:]
    ) -> MetricsSnapshot {
        let start = Date()
        var snapshot = populateCoreMetrics(sampler: sampler)

        if includeProcesses {
            let lists = processLists(runningApps: runningApps)
            snapshot.allProcesses = lists.all
            snapshot.processes = lists.byCPU
            snapshot.memoryProcesses = lists.byMemory
            snapshot.totalProcessCount = lists.totalCount
            snapshot.processesAvailable = !lists.all.isEmpty

            let diagnosis = diagnoseFreezeSuspects(
                allProcesses: lists.all,
                loadInfo: snapshot.loadInfo,
                memoryPressure: snapshot.memoryPressure,
                memoryCompressedGB: snapshot.memoryCompressedGB,
                memoryTotalGB: snapshot.memoryTotalGB
            )
            snapshot.freezeSuspects = diagnosis.suspects
            snapshot.ppidFanOuts = diagnosis.fanOuts
            snapshot.kernelTaskHint = diagnosis.kernelTaskHint
        } else {
            snapshot.processesAvailable = true
        }

        snapshot.sampledAt = Date()
        snapshot.collectDuration = Date().timeIntervalSince(start)
        return snapshot
    }

    /// 菜单栏后台轻量采集：仅调用 Mach / sysctl / getloadavg，不启动 ps 子进程，几乎零开销。
    static func collectLightweight(sampler: CPUSampler) -> MetricsSnapshot {
        let start = Date()
        var snapshot = populateCoreMetrics(sampler: sampler)
        snapshot.processesAvailable = true
        snapshot.sampledAt = Date()
        snapshot.collectDuration = Date().timeIntervalSince(start)
        return snapshot
    }

    private static func populateCoreMetrics(sampler: CPUSampler) -> MetricsSnapshot {
        var snapshot = MetricsSnapshot()
        snapshot.cpu = sampler.sample()

        let mem = readMemory()
        let gb = 1_073_741_824.0
        snapshot.memoryUsedGB = mem.usedBytes / gb
        snapshot.memoryTotalGB = mem.totalBytes / gb
        snapshot.memoryAppGB = mem.appBytes / gb
        snapshot.memoryWiredGB = mem.wiredBytes / gb
        snapshot.memoryCompressedGB = mem.compressedBytes / gb
        snapshot.memoryCachedGB = mem.cachedBytes / gb
        snapshot.swapUsedBytes = readSwapUsedBytes()
        snapshot.memoryAvailableRatio = mem.availableRatio
        snapshot.memoryPressure = readMemoryPressure(fallbackRatio: mem.availableRatio)

        let disk = readDiskSpace()
        snapshot.diskFreeGB = disk.freeBytes >= 0 ? Double(disk.freeBytes) / gb : -1
        snapshot.diskTotalGB = disk.totalBytes > 0 ? Double(disk.totalBytes) / gb : 0
        snapshot.uptimeSeconds = ProcessInfo.processInfo.systemUptime
        snapshot.loadInfo = readLoadInfo()
        return snapshot
    }

    static func readLoadInfo() -> SystemLoadInfo {
        var loads = [Double](repeating: 0, count: 3)
        let count = getloadavg(&loads, 3)
        let cores = max(1, ProcessInfo.processInfo.processorCount)
        let thermal = ProcessInfo.processInfo.thermalState
        if count == 3 {
            return SystemLoadInfo(
                load1: loads[0],
                load5: loads[1],
                load15: loads[2],
                logicalCores: cores,
                thermalState: thermal
            )
        }
        return SystemLoadInfo(logicalCores: cores, thermalState: thermal)
    }

    static func memorySummary() -> MemorySummary {
        let mem = readMemory()
        let gb = 1_073_741_824.0
        return MemorySummary(
            usedGB: mem.usedBytes / gb,
            compressedGB: mem.compressedBytes / gb,
            swapBytes: readSwapUsedBytes(),
            pressure: readMemoryPressure(fallbackRatio: mem.availableRatio)
        )
    }

    // MARK: 内存（对齐活动监视器公式：App 内存 + 联动内存 + 已压缩）

    private struct MemoryReading {
        let usedBytes: Double
        let totalBytes: Double
        let appBytes: Double
        let wiredBytes: Double
        let compressedBytes: Double
        let cachedBytes: Double
        let availableRatio: Double
    }

    private static func readMemory() -> MemoryReading {
        let total = Double(ProcessInfo.processInfo.physicalMemory)
        let pageSize = Double(getpagesize())

        var info = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer -> kern_return_t in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { raw in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, raw, &count)
            }
        }
        guard result == KERN_SUCCESS, total > 0 else {
            return MemoryReading(usedBytes: 0, totalBytes: total, appBytes: 0, wiredBytes: 0, compressedBytes: 0, cachedBytes: 0, availableRatio: 1)
        }

        let internalPages = UInt64(info.internal_page_count)
        let purgeablePages = UInt64(info.purgeable_count)
        let appPages = internalPages > purgeablePages ? (internalPages - purgeablePages) : 0
        let wiredPages = UInt64(info.wire_count)
        let compressedPages = UInt64(info.compressor_page_count)
        let cachedPages = UInt64(info.external_page_count) + purgeablePages

        let appBytes = Double(appPages) * pageSize
        let wiredBytes = Double(wiredPages) * pageSize
        let compressedBytes = Double(compressedPages) * pageSize
        let cachedBytes = Double(cachedPages) * pageSize
        let usedBytes = min(total, appBytes + wiredBytes + compressedBytes)
        let availableRatio = min(1, max(0, (total - usedBytes) / total))

        return MemoryReading(
            usedBytes: usedBytes,
            totalBytes: total,
            appBytes: appBytes,
            wiredBytes: wiredBytes,
            compressedBytes: compressedBytes,
            cachedBytes: cachedBytes,
            availableRatio: availableRatio
        )
    }

    private static func readMemoryPressure(fallbackRatio: Double) -> MemoryPressure {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0,
           let pressure = MemoryPressure(rawValue: Int(level)) {
            return pressure
        }
        if fallbackRatio < 0.10 { return .critical }
        if fallbackRatio < 0.25 { return .warning }
        return .normal
    }

    private static func readSwapUsedBytes() -> Int64 {
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 else { return 0 }
        return Int64(swap.xsu_used)
    }

    // MARK: 磁盘（优先采用 APFS 可用空间，与访达一致）

    static func diskFreeBytes() -> Int64 {
        readDiskSpace().freeBytes
    }

    private static func readDiskSpace() -> (freeBytes: Int64, totalBytes: Int64) {
        let rootURL = URL(fileURLWithPath: "/")
        if let values = try? rootURL.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
            .volumeTotalCapacityKey
        ]) {
            let free = values.volumeAvailableCapacityForImportantUsage
                ?? values.volumeAvailableCapacity.map(Int64.init)
                ?? -1
            let total = values.volumeTotalCapacity.map(Int64.init) ?? 0
            if free >= 0 { return (free, total) }
        }
        guard let attributes = try? FileManager.default.attributesOfFileSystem(forPath: "/") else {
            return (-1, 0)
        }
        let free = (attributes[.systemFreeSize] as? NSNumber)?.int64Value ?? -1
        let total = (attributes[.systemSize] as? NSNumber)?.int64Value ?? 0
        return (free, total)
    }

    // MARK: 时长解析（ps etime / time: [[dd-]hh:]mm:ss[.cc]）

    static func parseElapsedSeconds(_ raw: String) -> TimeInterval {
        parseDurationString(raw)
    }

    static func parseCPUTimeSeconds(_ raw: String) -> TimeInterval {
        parseDurationString(raw)
    }

    private static func parseDurationString(_ raw: String) -> TimeInterval {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }

        var days: Double = 0
        var timePart = trimmed
        let daySplit = trimmed.split(separator: "-", maxSplits: 1)
        if daySplit.count == 2 {
            days = Double(daySplit[0]) ?? 0
            timePart = String(daySplit[1])
        }

        let parts = timePart.split(separator: ":").map(String.init)
        switch parts.count {
        case 3:
            let h = Double(parts[0]) ?? 0
            let m = Double(parts[1]) ?? 0
            let s = Double(parts[2]) ?? 0
            return days * 86_400 + h * 3_600 + m * 60 + s
        case 2:
            let m = Double(parts[0]) ?? 0
            let s = Double(parts[1]) ?? 0
            return days * 86_400 + m * 60 + s
        case 1:
            return days * 86_400 + (Double(parts[0]) ?? 0)
        default:
            return 0
        }
    }

    // MARK: 进程采集与 4 级强杀策略

    private static let fatalProcessNames: Set<String> = [
        "MacCare", "launchd", "kernel_task"
    ]

    private static let sessionDestructiveNames: Set<String> = [
        "WindowServer", "loginwindow", "launchd", "kernel_task"
    ]

    private static let protectedProcessNames: Set<String> = [
        "MacCare", "launchd", "kernel_task", "WindowServer", "loginwindow",
        "Dock", "Finder", "cfprefsd", "mds", "mds_stores", "sysmond", "trustd",
        "powerd", "backupd", "distnoted", "coreaudiod", "bluetoothd", "ControlCenter",
        "NotificationCenter", "SystemUIServer", "TextInputMenuAgent",
        "TextInputSwitcher", "PressAndHold", "SogouInput", "SCIM", "Siri",
        "Siri AI", "cloudd", "bird", "nsurlsessiond", "UserEventAgent"
    ]

    private static let systemPathPrefixes = [
        "/System/Library/",
        "/usr/libexec/",
        "/usr/sbin/",
        "/sbin/",
        "/Library/Apple/"
    ]

    private static let inputMethodKeywords = [
        "InputMethod", "SogouInput", "SCIM", "BaiduInput", "Rime", "Squirrel"
    ]

    private static let knownOrphanHelperKeywords = [
        "mcp", "node", "python", "uvicorn", "cagent", "vite", "webpack",
        "esbuild", "tsx", "claude", "codex", "docker"
    ]

    /// 读取进程真实物理内存占用（phys_footprint），与活动监视器一致；失败时回退 RSS。
    private static func physicalFootprint(pid: Int32) -> Int64? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { ptr -> Int32 in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rusagePtr in
                proc_pid_rusage(pid, RUSAGE_INFO_V4, rusagePtr)
            }
        }
        guard result == 0 else { return nil }
        return Int64(info.ri_phys_footprint)
    }

    private struct RawProcessRow {
        let pid: Int32
        let ppid: Int32
        let uid: UInt32
        let state: String
        let cpu: Double
        let elapsedSeconds: TimeInterval
        let cpuTimeSeconds: TimeInterval
        let rssKB: Int64
        let path: String
    }

    static func parseProcessOutput(
        _ output: String,
        runningApps: [Int32: RunningAppMeta] = [:],
        currentUID: UInt32 = SystemProbe.currentUID,
        currentPID: Int32 = SystemProbe.currentPID,
        resolveFootprint: ((Int32) -> Int64?)? = nil,
        memoryHighThreshold: Int64 = 500 * 1024 * 1024
    ) -> [ProcessItem] {
        var rows: [RawProcessRow] = []
        var childCounts: [Int32: Int] = [:]

        for line in output.split(separator: "\n") {
            let parts = line.split(maxSplits: 8, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 9,
                  let pid = Int32(String(parts[0])),
                  let ppid = Int32(String(parts[1])),
                  let uid = UInt32(String(parts[2])),
                  let cpu = Double(String(parts[4])),
                  let rssKB = Int64(String(parts[7])) else { continue }

            let state = String(parts[3])
            let elapsed = parseElapsedSeconds(String(parts[5]))
            let cpuTime = parseCPUTimeSeconds(String(parts[6]))
            let path = String(parts[8]).trimmingCharacters(in: .whitespaces)
            guard !(path as NSString).lastPathComponent.isEmpty else { continue }

            rows.append(RawProcessRow(
                pid: pid,
                ppid: ppid,
                uid: uid,
                state: state,
                cpu: cpu,
                elapsedSeconds: elapsed,
                cpuTimeSeconds: cpuTime,
                rssKB: rssKB,
                path: path
            ))
            if ppid > 0 {
                childCounts[ppid, default: 0] += 1
            }
        }

        return rows.map { row in
            let binaryName = (row.path as NSString).lastPathComponent
            let appMeta = runningApps[row.pid]
            let displayName = appMeta?.localizedName ?? binaryName
            let bundleID = appMeta?.bundleIdentifier

            let isSystemPath = systemPathPrefixes.contains { row.path.hasPrefix($0) }
            let isAppleService = binaryName.hasPrefix("com.apple.")
                || (bundleID?.hasPrefix("com.apple.") ?? false)
            let isInputMethod = row.path.contains("/Input Methods/")
                || inputMethodKeywords.contains { row.path.contains($0) || binaryName.contains($0) }
            let isProtectedName = protectedProcessNames.contains(binaryName)
                || protectedProcessNames.contains(displayName)

            let kind: ProcessKind
            if isSystemPath || isInputMethod || isProtectedName || row.uid == 0 || row.uid != currentUID {
                kind = .system
            } else if appMeta?.isRegularApp == true {
                kind = .app
            } else {
                kind = .background
            }

            let ownedByUser = (row.uid == currentUID)
            let isFatal = row.pid <= 1
                || row.pid == currentPID
                || fatalProcessNames.contains(binaryName)
                || fatalProcessNames.contains(displayName)

            let policy: TerminatePolicy
            if isFatal {
                policy = .forbidden
            } else if !ownedByUser {
                policy = .privilegedSystem
            } else if isSystemPath || isInputMethod || isProtectedName || isAppleService {
                policy = .restartableSystem
            } else {
                policy = .normal
            }

            let isSessionDestructive = sessionDestructiveNames.contains(binaryName)
                || sessionDestructiveNames.contains(displayName)

            // 批量「释放内存」严格仅允许常规用户进程，绝对不自动包含系统/输入法/Apple XPC 进程。
            let isSafeReleaseCandidate = (policy == .normal) && (kind != .system) && !isAppleService

            let rssBytes = row.rssKB * 1024
            let memoryBytes: Int64
            if ownedByUser, let footprint = resolveFootprint?(row.pid), footprint > 0 {
                memoryBytes = footprint
            } else {
                memoryBytes = rssBytes
            }

            return ProcessItem(
                pid: row.pid,
                ppid: row.ppid,
                uid: row.uid,
                state: row.state,
                name: binaryName,
                displayName: displayName,
                executablePath: row.path,
                bundleIdentifier: bundleID,
                cpu: row.cpu,
                memoryBytes: memoryBytes,
                elapsedSeconds: row.elapsedSeconds,
                cpuTimeSeconds: row.cpuTimeSeconds,
                childCount: childCounts[row.pid] ?? 0,
                isHighCPU: row.cpu > 30,
                isHighMemory: memoryBytes >= memoryHighThreshold,
                kind: kind,
                terminatePolicy: policy,
                isSessionDestructive: isSessionDestructive,
                isSafeReleaseCandidate: isSafeReleaseCandidate
            )
        }
    }

    static func processLists(
        limit: Int = 30,
        runningApps: [Int32: RunningAppMeta] = [:]
    ) -> (all: [ProcessItem], byCPU: [ProcessItem], byMemory: [ProcessItem], totalCount: Int) {
        let result = Command.run("/bin/ps", ["-Ao", "pid=,ppid=,uid=,state=,%cpu=,etime=,time=,rss=,comm="], timeout: 3)
        guard result.succeeded else { return ([], [], [], 0) }
        let all = parseProcessOutput(
            result.output,
            runningApps: runningApps,
            resolveFootprint: physicalFootprint(pid:)
        )
        return (
            all: all,
            byCPU: Array(all.sorted { $0.cpu > $1.cpu }.prefix(limit)),
            byMemory: Array(all.sorted { $0.memoryBytes > $1.memoryBytes }.prefix(limit)),
            totalCount: all.count
        )
    }

    // MARK: 卡死诊断与归因（源自 macos-load-doctor & mac-cleanup-process）

    static func parentChain(for pid: Int32, in map: [Int32: ProcessItem], maxDepth: Int = 8) -> [ProcessItem] {
        var chain: [ProcessItem] = []
        var visited: Set<Int32> = [pid]
        var cursor = map[pid]?.ppid ?? 0
        while cursor > 0, chain.count < maxDepth, !visited.contains(cursor) {
            visited.insert(cursor)
            if let parent = map[cursor] {
                chain.append(parent)
                cursor = parent.ppid
            } else {
                break
            }
        }
        return chain
    }

    static func diagnoseFreezeSuspects(
        allProcesses: [ProcessItem],
        loadInfo: SystemLoadInfo,
        memoryPressure: MemoryPressure,
        memoryCompressedGB: Double,
        memoryTotalGB: Double
    ) -> (suspects: [FreezeSuspect], fanOuts: [(parent: ProcessItem?, ppid: Int32, childCount: Int)], kernelTaskHint: String?) {
        var map: [Int32: ProcessItem] = [:]
        var ppidCounts: [Int32: Int] = [:]
        for p in allProcesses {
            map[p.pid] = p
            if p.ppid > 1 {
                ppidCounts[p.ppid, default: 0] += 1
            }
        }

        let fanOuts: [(parent: ProcessItem?, ppid: Int32, childCount: Int)] = ppidCounts
            .filter { $0.value >= 5 }
            .sorted { $0.value > $1.value }
            .prefix(10)
            .map { (parent: map[$0.key], ppid: $0.key, childCount: $0.value) }

        var scoredSuspects: [(suspect: FreezeSuspect, score: Double)] = []
        let highMemThreshold: Int64 = (memoryPressure == .normal)
            ? 2 * 1_073_741_824
            : 1_073_741_824

        for p in allProcesses {
            // 不可结束的保护内核/自身进程不进入可强杀嫌疑列表（kernel_task 单独走智能归因提示）
            guard p.terminatePolicy != .forbidden else { continue }

            var reasons: [String] = []
            var severity: FreezeSeverity = .warning
            var score: Double = 0

            if p.isUninterruptible {
                reasons.append("I/O 卡死 (U 状态)")
                severity = .critical
                score += 1_000
            }
            if p.isZombie {
                reasons.append("僵尸进程 (Z 状态)")
                score += 450
            }
            if p.isStopped {
                reasons.append("已挂起暂停 (T 状态)")
                score += 320
            }
            if p.cpu >= 80 {
                reasons.append("CPU 飙高 (\(String(format: "%.0f%%", p.cpu)))")
                if p.cpu >= 150 {
                    severity = .critical
                }
                score += 300 + p.cpu
            }
            if p.cpuTimeSeconds >= 1_800 && p.cpu >= 30 {
                reasons.append("持续高耗能 (累计 \(p.cpuTimeText))")
                score += 180 + min(200, p.cpuTimeSeconds / 60)
            }
            if p.childCount >= 12 {
                reasons.append("子进程风暴 (\(p.childCount) 个子进程)")
                if p.childCount >= 25 {
                    severity = .critical
                }
                score += 250 + Double(p.childCount * 8)
            }
            if p.memoryBytes >= highMemThreshold {
                reasons.append("内存异常偏高 (\(p.memoryText))")
                score += 150 + Double(p.memoryBytes) / 100_000_000.0
            }

            let lowerName = p.name.lowercased()
            let lowerPath = p.executablePath.lowercased()
            let isKnownHelper = knownOrphanHelperKeywords.contains {
                lowerName.contains($0) || lowerPath.contains($0)
            }
            let isApple = p.name.hasPrefix("com.apple.") || (p.bundleIdentifier?.hasPrefix("com.apple.") ?? false)
            if p.ppid == 1 && p.kind == .background && !isApple && p.elapsedSeconds >= 86_400 &&
                (p.memoryBytes >= 500 * 1_048_576 || isKnownHelper) {
                reasons.append("疑似长期残留孤儿进程 (运行 \(p.elapsedText))")
                score += 200
            }

            guard !reasons.isEmpty else { continue }

            let chain = parentChain(for: p.pid, in: map)
            let chainText = chain.isEmpty
                ? "父进程 PID \(p.ppid)"
                : chain.map { "\($0.displayName)(\($0.pid))" }.joined(separator: " → ")

            scoredSuspects.append((
                suspect: FreezeSuspect(
                    process: p,
                    severity: severity,
                    reasons: reasons,
                    parentChainSummary: chainText
                ),
                score: score
            ))
        }

        let suspects = scoredSuspects
            .sorted {
                if $0.suspect.severity != $1.suspect.severity {
                    return $0.suspect.severity > $1.suspect.severity
                }
                return $0.score > $1.score
            }
            .prefix(20)
            .map(\.suspect)

        var kernelTaskHint: String?
        if let kt = allProcesses.first(where: { $0.name == "kernel_task" }), kt.cpu >= 40 {
            let compressedRatio = memoryTotalGB > 0 ? memoryCompressedGB / memoryTotalGB : 0
            var cause = "设备散热或负载触发了系统保护"
            if memoryPressure != .normal || compressedRatio >= 0.20 {
                cause = "内存压缩过高（已压缩 \(String(format: "%.1f GB", memoryCompressedGB))，压力\(memoryPressure.label)）"
            } else if loadInfo.thermalState == .serious || loadInfo.thermalState == .critical {
                cause = "设备温度处于「\(loadInfo.thermalLabel)」状态，内核主动插入空转降频"
            }
            let topCulprit = suspects.first?.process.displayName
                ?? allProcesses.first(where: { $0.pid != kt.pid && $0.terminatePolicy != .forbidden })?.displayName
            let targetHint = topCulprit.map { "建议先强制结束「\($0)」等高占用进程来缓解源头压力。" } ?? "请优先关闭下方高占用或异常子进程。"
            kernelTaskHint = "kernel_task 当前占用 \(kt.cpuText)，切勿尝试结束它！它是 macOS 的过热/内存保护机制，主因是\(cause)。\(targetHint)"
        } else if loadInfo.loadRatio >= 1.5 && !allProcesses.contains(where: { $0.cpu >= 80 && $0.terminatePolicy != .forbidden }) {
            let fanOutDesc = fanOuts.first.map {
                let name = $0.parent?.displayName ?? "PID \($0.ppid)"
                return "当前「\(name)」挂载了 \($0.childCount) 个子进程，"
            } ?? ""
            kernelTaskHint = "系统负载偏高（1 分钟负载 \(String(format: "%.1f", loadInfo.load1)) / \(loadInfo.logicalCores) 核），但无单一进程占满 CPU；\(fanOutDesc)通常意味着大量短生命周期小进程、子进程风暴或磁盘 I/O 阻塞。"
        }

        return (suspects: Array(suspects), fanOuts: fanOuts, kernelTaskHint: kernelTaskHint)
    }

    // MARK: 设备档案、电池健康与用户开机自启项

    static func profile() -> SystemProfile {
        var profile = SystemProfile()
        let version = ProcessInfo.processInfo.operatingSystemVersion
        profile.osVersion = "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        profile.model = sysctlString("hw.model") ?? "未知型号"
        profile.chip = sysctlString("machdep.cpu.brand_string") ?? "Apple Silicon"
        let apps = (try? FileManager.default.contentsOfDirectory(atPath: "/Applications")) ?? []
        profile.appCount = "\(apps.filter { $0.hasSuffix(".app") }.count) 个"
        profile.battery = batteryStatus()
        profile.batteryHealth = batteryHealthInfo()
        return profile
    }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard name.withCString({ sysctlbyname($0, nil, &size, nil, 0) }) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard name.withCString({ sysctlbyname($0, &buffer, &size, nil, 0) }) == 0 else { return nil }
        return String(cString: buffer)
    }

    private static func batteryStatus() -> String {
        let result = Command.run("/usr/bin/pmset", ["-g", "batt"], timeout: 3)
        guard result.succeeded,
              let line = result.output.split(separator: "\n").first(where: { $0.contains("%") }),
              let range = line.range(of: "[0-9]+%", options: .regularExpression) else {
            return "无电池信息（台式机或电源直连）"
        }
        let percent = String(line[range])
        let state: String
        if line.contains("charged") {
            state = "已充满"
        } else if line.contains("charging") && !line.contains("discharging") {
            state = "充电中"
        } else if result.output.contains("AC Power") {
            state = "电源供电"
        } else {
            state = "使用电池"
        }
        return "\(percent) · \(state)"
    }

    static func batteryHealthInfo() -> String {
        let result = Command.run("/usr/sbin/ioreg", ["-rc", "AppleSmartBattery"], timeout: 3)
        guard result.succeeded, !result.output.isEmpty else {
            return "无电池硬件数据"
        }

        func extractInt(_ key: String) -> Int? {
            let pattern = "\"\(key)\"\\s*=\\s*([0-9]+)"
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: result.output, range: NSRange(result.output.startIndex..., in: result.output)),
                  let range = Range(match.range(at: 1), in: result.output) else { return nil }
            return Int(result.output[range])
        }

        let cycles = extractInt("CycleCount")
        let design = extractInt("DesignCapacity")
        let rawMax = extractInt("AppleRawMaxCapacity") ?? extractInt("FullChargeCapacity")

        var parts: [String] = []
        if let rawMax, let design, design > 0 {
            let pct = min(100, max(1, Int(round(Double(rawMax) / Double(design) * 100))))
            parts.append("健康度约 \(pct)%")
        }
        if let cycles {
            parts.append("\(cycles) 次循环")
        }
        return parts.isEmpty ? "无电池硬件数据" : parts.joined(separator: " · ")
    }

    static func checkSoftwareUpdate() -> String {
        let result = Command.run("/usr/sbin/softwareupdate", ["-l"], timeout: 30)
        if result.timedOut { return "检查超时，已跳过" }
        if result.output.contains("No new software") || result.output.contains("没有可用的新软件") {
            return "已是最新"
        }
        if result.output.contains("Label:") || result.output.contains("recommended") {
            return "有可用更新"
        }
        return result.succeeded ? "无可用更新" : "无法检查（状态码 \(result.status)）"
    }

    static func scanUserLaunchAgents() -> [LaunchAgentItem] {
        let agentsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents")
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: agentsDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [] }

        let plistURLs = urls.filter { $0.pathExtension.lowercased() == "plist" }
        guard !plistURLs.isEmpty else { return [] }

        // 读取 launchctl list 以匹配实时 PID 和退出状态码
        var runtimeMap: [String: (pid: Int32?, exitStatus: Int32?)] = [:]
        let listRes = Command.run("/bin/launchctl", ["list"], timeout: 3)
        if listRes.succeeded {
            for line in listRes.output.split(separator: "\n").dropFirst() {
                let cols = line.split(maxSplits: 2, whereSeparator: { $0 == " " || $0 == "\t" })
                guard cols.count == 3 else { continue }
                let pidVal = Int32(String(cols[0]))
                let exitVal = Int32(String(cols[1]))
                let label = String(cols[2]).trimmingCharacters(in: .whitespaces)
                runtimeMap[label] = (pidVal, exitVal)
            }
        }

        // 读取用户域 disabled 列表
        var disabledMap: [String: Bool] = [:]
        let disabledRes = Command.run("/bin/launchctl", ["print-disabled", "gui/\(currentUID)"], timeout: 3)
        if disabledRes.succeeded {
            for line in disabledRes.output.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("\""), let eqRange = trimmed.range(of: "\" => ") else { continue }
                let start = trimmed.index(after: trimmed.startIndex)
                let label = String(trimmed[start..<eqRange.lowerBound])
                let val = String(trimmed[eqRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                if val == "disabled" || val == "true" {
                    disabledMap[label] = true
                } else if val == "enabled" || val == "false" {
                    disabledMap[label] = false
                }
            }
        }

        var items: [LaunchAgentItem] = []
        for url in plistURLs {
            guard let data = try? Data(contentsOf: url),
                  let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                continue
            }
            let label = (dict["Label"] as? String) ?? url.deletingPathExtension().lastPathComponent
            let program: String
            if let prog = dict["Program"] as? String {
                program = prog
            } else if let args = dict["ProgramArguments"] as? [String], let first = args.first {
                program = first
            } else {
                program = "未知程序"
            }

            let runtime = runtimeMap[label]
            let plistDisabled = (dict["Disabled"] as? Bool) ?? false
            let isEnabled = !(disabledMap[label] ?? plistDisabled)
            let exitCode = runtime?.exitStatus
            let isAbnormal = (exitCode != nil && exitCode != 0 && exitCode != -9 && runtime?.pid == nil)

            items.append(LaunchAgentItem(
                label: label,
                plistPath: url.path,
                programSummary: (program as NSString).lastPathComponent,
                pid: runtime?.pid,
                lastExitStatus: exitCode,
                isEnabled: isEnabled,
                isAbnormalExit: isAbnormal
            ))
        }

        return items.sorted {
            if $0.isAbnormalExit != $1.isAbnormalExit { return $0.isAbnormalExit }
            if ($0.pid != nil) != ($1.pid != nil) { return $0.pid != nil }
            return $0.label < $1.label
        }
    }
}
