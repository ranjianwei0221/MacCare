import Foundation
import Combine
import AppKit

/// 状态与调度层：所有 @Published 写入回到主线程；采集串行化并带代际令牌防止乱序覆盖。
final class Optimizer: ObservableObject {
    @Published private(set) var snapshot = MetricsSnapshot.empty
    @Published private(set) var health = HealthAssessment.initial
    @Published private(set) var profile = SystemProfile.placeholder
    @Published private(set) var lastCheckSteps: [CheckStepResult] = []
    @Published private(set) var lastExternalAppPID: Int32 = -1

    @Published var selectedTab = 0 {
        didSet {
            if selectedTab == 4 && launchAgents.isEmpty {
                refreshLaunchAgents()
            }
            refreshMetrics()
        }
    }
    @Published var isRunning = false
    @Published var autoRefresh = true
    @Published var progress: Double = 0
    @Published var status = "准备就绪"
    @Published var detail = "点击按钮开始检查当前用户环境"
    @Published var actionResult = ""
    @Published var actionResultIsWarning = false

    // 窗口可见性（菜单栏常驻模式在主窗口关闭后自动降级为 10 秒超轻量采集）
    @Published var isMainWindowVisible = true

    // 进程管理与分级强杀
    @Published var processSort: ProcessSort = .cpu
    @Published var processFilter: ProcessFilter = .all
    @Published var processSearchText = ""
    @Published var pendingTerminateProcess: ProcessItem?
    @Published var pendingForceTerminate = false
    @Published var pendingTerminateTree = false
    @Published var inspectedProcess: ProcessItem?

    // 系统组件急救确认与菜单栏内联确认
    @Published var pendingQuickAction: SystemQuickAction?
    @Published var menuBarConfirmProcess: ProcessItem?
    @Published var menuBarConfirmAction: SystemQuickAction?
    @Published var confirmEmptyTrash = false
    @Published var confirmCleanDev = false

    // 释放内存（交互式勾选 Sheet）
    @Published var showMemoryReleaseSheet = false
    @Published var selectedMemoryReleasePIDs: Set<Int32> = []

    // 缓存扫描与按应用勾选清理
    @Published var cacheDaysThreshold: Int = 7
    @Published var cacheScan: CacheScanResult?
    @Published var isScanningCaches = false
    @Published var showCacheCleanSheet = false
    @Published var selectedCacheBundles: Set<String> = []

    // 深度清理（过期日志 / 开发缓存 / 废纸篓）
    @Published var extraCleanup: ExtraCleanupScanResult?
    @Published var isScanningExtraCleanup = false
    @Published var selectedDevCachePaths: Set<String> = []

    // 用户自启项 (LaunchAgents)
    @Published var launchAgents: [LaunchAgentItem] = []
    @Published var isLoadingLaunchAgents = false

    // 系统更新与诊断报告
    @Published var updateCheckRunning = false
    @Published var lastReportURL: URL?

    private let probeQueue = DispatchQueue(label: "local.mac-care.probe", qos: .utility)
    private let slowQueue = DispatchQueue(label: "local.mac-care.slow", qos: .utility)
    private let maintenanceQueue = DispatchQueue(label: "local.mac-care.maintenance", qos: .userInitiated)
    private let cpuSampler = CPUSampler()
    private var generation: UInt64 = 0
    private var timer: AnyCancellable?
    private var workspaceObserver: NSObjectProtocol?
    private var started = false

    var logURL: URL { Logger.shared.fileURL }

    // MARK: 生命周期

    func start() {
        guard !started else { return }
        started = true
        observeActiveApp()
        refreshProfile()
        probeQueue.async { _ = self.cpuSampler.sample() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.refreshMetrics(forceProcesses: true)
        }
        startTimer(interval: 6)
    }

    func stop() {
        stopTimer()
        if let observer = workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            workspaceObserver = nil
        }
        started = false
    }

    private func observeActiveApp() {
        guard workspaceObserver == nil else { return }
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != getpid() {
            lastExternalAppPID = front.processIdentifier
        }
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != getpid() else { return }
            self?.lastExternalAppPID = app.processIdentifier
        }
    }

    func startTimer(interval: TimeInterval = 6) {
        timer?.cancel()
        timer = Timer.publish(every: interval, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self,
                      self.autoRefresh,
                      !self.isRunning,
                      !self.isScanningCaches,
                      !self.isScanningExtraCleanup else { return }
                self.refreshMetrics()
            }
    }

    func stopTimer() {
        timer?.cancel()
        timer = nil
    }

    func handleMainWindowVisibilityChanged(_ visible: Bool) {
        isMainWindowVisible = visible
        if visible {
            startTimer(interval: 6)
            if autoRefresh && !isRunning && !isScanningCaches {
                refreshMetrics(forceProcesses: true)
            }
        } else {
            // 主窗口关闭但菜单栏常驻时，降频为 10 秒超轻量采集（不跑 ps）
            startTimer(interval: 10)
        }
    }

    func handleAppBecameActive() {
        if isMainWindowVisible {
            startTimer(interval: 6)
            if autoRefresh && !isRunning && !isScanningCaches {
                refreshMetrics()
            }
        }
    }

    func refreshNowForMenuBar() {
        refreshMetrics(forceProcesses: true)
    }

    // MARK: 采集

    private func collectRunningAppsMap() -> [Int32: RunningAppMeta] {
        var map: [Int32: RunningAppMeta] = [:]
        for app in NSWorkspace.shared.runningApplications {
            let name = app.localizedName ?? ""
            if !name.isEmpty {
                map[app.processIdentifier] = RunningAppMeta(
                    localizedName: name,
                    bundleIdentifier: app.bundleIdentifier,
                    isRegularApp: app.activationPolicy == .regular
                )
            }
        }
        return map
    }

    func refreshMetrics(forceProcesses: Bool = false) {
        generation &+= 1
        let token = generation

        let needsProcesses = forceProcesses || (isMainWindowVisible && (selectedTab == 0 || selectedTab == 1 || selectedTab == 2))
        let lightweightOnly = !isMainWindowVisible && !forceProcesses
        let runningApps = needsProcesses ? collectRunningAppsMap() : [:]

        probeQueue.async {
            let fresh: MetricsSnapshot
            if lightweightOnly {
                fresh = SystemProbe.collectLightweight(sampler: self.cpuSampler)
            } else {
                fresh = SystemProbe.collect(
                    sampler: self.cpuSampler,
                    includeProcesses: needsProcesses,
                    runningApps: runningApps
                )
            }

            DispatchQueue.main.async {
                guard token == self.generation else { return }
                var merged = fresh
                if !needsProcesses {
                    merged.allProcesses = self.snapshot.allProcesses
                    merged.processes = self.snapshot.processes
                    merged.memoryProcesses = self.snapshot.memoryProcesses
                    merged.freezeSuspects = self.snapshot.freezeSuspects
                    merged.ppidFanOuts = self.snapshot.ppidFanOuts
                    merged.kernelTaskHint = self.snapshot.kernelTaskHint
                    merged.totalProcessCount = self.snapshot.totalProcessCount
                    merged.processesAvailable = self.snapshot.processesAvailable
                }
                if merged.cpu == nil { merged.cpu = self.snapshot.cpu }
                self.snapshot = merged
                self.health = Health.evaluate(merged)
            }
        }
    }

    func refreshProfile() {
        probeQueue.async {
            let value = SystemProbe.profile()
            DispatchQueue.main.async {
                var merged = value
                if self.profile.softwareStatus != SystemProfile.placeholder.softwareStatus {
                    merged.softwareStatus = self.profile.softwareStatus
                }
                self.profile = merged
            }
        }
    }

    func checkSoftwareUpdate() {
        guard !updateCheckRunning else { return }
        updateCheckRunning = true
        slowQueue.async {
            let value = SystemProbe.checkSoftwareUpdate()
            Logger.shared.log("系统更新检查：\(value)")
            DispatchQueue.main.async {
                self.updateCheckRunning = false
                var updated = self.profile
                updated.softwareStatus = value
                self.profile = updated
            }
        }
    }

    func parentChain(for process: ProcessItem) -> [ProcessItem] {
        let map = Dictionary(uniqueKeysWithValues: snapshot.allProcesses.map { ($0.pid, $0) })
        return SystemProbe.parentChain(for: process.pid, in: map)
    }

    // MARK: 一键检查与优化（只读体检 + 刷新本地 DNS，展示每步结果）

    func optimize() {
        guard !isRunning else { return }
        isRunning = true
        isScanningCaches = true
        progress = 0
        status = "正在检查系统…"
        detail = "采集状态并只读扫描，不会自动删除文件或强杀应用"
        actionResult = ""
        actionResultIsWarning = false
        lastCheckSteps = []
        let days = cacheDaysThreshold
        Logger.shared.log("开始一键检查与优化（v4.0）")

        struct Step {
            let title: String
            let detail: String
            let run: () -> (summary: String, ok: Bool)
        }

        let steps: [Step] = [
            Step(title: "检查系统负载与卡死风险", detail: "评估 Load Average、温控状态与异常进程") { [weak self] in
                guard let self else { return ("完成", true) }
                let load = SystemProbe.readLoadInfo()
                let suspectsCount = self.snapshot.freezeSuspects.count
                if !load.isOverloaded && suspectsCount == 0 {
                    return ("负载正常（\(String(format: "%.2f", load.load1)) / \(load.logicalCores) 核），未发现卡死进程", true)
                }
                return ("负载 \(String(format: "%.2f", load.load1)) / \(load.logicalCores) 核，发现 \(suspectsCount) 个异常/高占用嫌疑进程", false)
            },
            Step(title: "检查磁盘空间", detail: "读取 APFS 可用空间") {
                let free = SystemProbe.diskFreeBytes()
                return free >= 0
                    ? ("可用 \(Format.bytes(free))", free >= 25 * 1_073_741_824)
                    : ("读取失败", false)
            },
            Step(title: "扫描过期缓存", detail: "只读扫描 \(days) 天前未修改的普通缓存文件") { [weak self] in
                let scan = CacheScanner.scan(olderThanDays: days)
                DispatchQueue.main.async { self?.cacheScan = scan }
                if scan.isEmpty {
                    return ("未发现过期缓存", true)
                }
                return ("发现 \(scan.bundles.count) 个目录共 \(scan.count) 项（\(Format.bytes(scan.totalBytes))），可勾选清理", true)
            },
            Step(title: "刷新 DNS 缓存", detail: "刷新当前用户本地解析缓存") {
                let dns = Maintenance.flushDNS()
                return (dns.text, dns.ok)
            },
            Step(title: "评估内存与高占用进程", detail: "检查内核内存压力与后台占用") { [weak self] in
                guard let self else { return ("完成", true) }
                let pressure = self.snapshot.memoryPressure
                let candidateCount = self.memoryReleaseCandidates.count
                if pressure == .normal && candidateCount == 0 {
                    return ("内存压力正常，无明显高占用后台进程", true)
                }
                return ("内存压力\(pressure.label)，发现 \(candidateCount) 个可释放的高内存进程", pressure == .normal)
            }
        ]

        maintenanceQueue.async {
            var results: [CheckStepResult] = []
            for (index, step) in steps.enumerated() {
                DispatchQueue.main.async {
                    self.status = step.title
                    self.detail = step.detail
                    self.progress = Double(index) / Double(steps.count)
                }
                let outcome = step.run()
                let entry = CheckStepResult(title: step.title, summary: outcome.summary, ok: outcome.ok)
                results.append(entry)
                Logger.shared.log("\(step.title)：\(outcome.summary)")
                DispatchQueue.main.async {
                    self.lastCheckSteps = results
                    self.progress = Double(index + 1) / Double(steps.count)
                }
            }
            DispatchQueue.main.async {
                self.isScanningCaches = false
                self.isRunning = false
                self.progress = 1
                self.status = "系统检查完成"
                self.detail = "已汇总检查结果。清理缓存、强杀进程或释放内存均由你确认后执行。"
                self.actionResult = "检查完成，未自动删除任何文件"
                self.actionResultIsWarning = false
                self.refreshMetrics(forceProcesses: true)
            }
        }
    }

    // MARK: 缓存（扫描 → 分目录勾选 → 清理）

    func scanCaches() {
        guard !isScanningCaches, !isRunning else { return }
        isScanningCaches = true
        actionResult = ""
        let days = cacheDaysThreshold
        maintenanceQueue.async {
            let scan = CacheScanner.scan(olderThanDays: days)
            Logger.shared.log("缓存扫描（>\(days)天）：检查 \(scan.scannedCount) 项，可清理 \(scan.bundles.count) 个目录 / \(scan.count) 项 / \(Format.bytes(scan.totalBytes))，跳过 \(scan.skippedBundles.count) 个受保护目录")
            DispatchQueue.main.async {
                self.cacheScan = scan
                self.isScanningCaches = false
                self.actionResult = scan.isEmpty
                    ? "扫描完成：未发现 \(days) 天前的过期缓存"
                    : "扫描完成：\(scan.bundles.count) 个目录共 \(scan.count) 项（\(Format.bytes(scan.totalBytes))）"
                self.actionResultIsWarning = false
            }
        }
    }

    func prepareCacheCleanSheet() {
        guard let scan = cacheScan, !scan.isEmpty else { return }
        selectedCacheBundles = Set(scan.bundles.map(\.bundleName))
        showCacheCleanSheet = true
    }

    var selectedCacheTotalBytes: Int64 {
        guard let scan = cacheScan else { return 0 }
        return scan.bundles
            .filter { selectedCacheBundles.contains($0.bundleName) }
            .reduce(0) { $0 + $1.totalBytes }
    }

    var selectedCacheFileCount: Int {
        guard let scan = cacheScan else { return 0 }
        return scan.bundles
            .filter { selectedCacheBundles.contains($0.bundleName) }
            .reduce(0) { $0 + $1.fileCount }
    }

    func cleanSelectedCaches() {
        guard let scan = cacheScan, !isRunning else { return }
        let chosen = scan.bundles.filter { selectedCacheBundles.contains($0.bundleName) }
        guard !chosen.isEmpty else { return }

        showCacheCleanSheet = false
        isRunning = true
        status = "正在清理所选过期缓存…"
        detail = "仅删除勾选目录中 \(scan.daysThreshold) 天前修改的普通文件，保留目录与数据库"

        maintenanceQueue.async {
            let result = CacheScanner.clean(bundles: chosen)
            let remaining = scan.bundles.filter { !self.selectedCacheBundles.contains($0.bundleName) }
            DispatchQueue.main.async {
                self.isRunning = false
                self.status = "缓存清理完成"
                self.detail = "已清理 \(result.cleanedBundleCount) 个目录，删除 \(result.removed) 项，失败 \(result.failed) 项"
                self.actionResult = "释放约 \(Format.bytes(result.reclaimedBytes))（删除 \(result.removed) 项）"
                self.actionResultIsWarning = (result.failed > 0 && result.removed == 0)
                if remaining.isEmpty {
                    self.cacheScan = nil
                } else {
                    var updated = scan
                    updated.bundles = remaining
                    self.cacheScan = updated
                }
                self.selectedCacheBundles.removeAll()
                self.refreshMetrics()
            }
        }
    }

    // MARK: 深度清理（只读扫描：旧日志 / 开发缓存 / 废纸篓）

    func scanExtraCleanup() {
        guard !isScanningExtraCleanup, !isRunning else { return }
        isScanningExtraCleanup = true
        maintenanceQueue.async {
            let res = ExtraCleaner.scanAll(olderThanDays: 14)
            DispatchQueue.main.async {
                self.extraCleanup = res
                self.selectedDevCachePaths = Set(res.devCaches.map(\.path))
                self.isScanningExtraCleanup = false
                self.actionResult = "深度扫描完成：旧日志 \(Format.bytes(res.oldLogsBytes)) · 开发缓存 \(Format.bytes(res.devCaches.reduce(0) { $0 + $1.totalBytes })) · 废纸篓 \(Format.bytes(res.trashBytes))"
                self.actionResultIsWarning = false
            }
        }
    }

    func cleanOldLogs() {
        guard let scan = extraCleanup, !scan.oldLogFiles.isEmpty, !isRunning else { return }
        isRunning = true
        maintenanceQueue.async {
            let res = ExtraCleaner.cleanOldLogs(scan.oldLogFiles)
            let refreshed = ExtraCleaner.scanAll(olderThanDays: 14)
            DispatchQueue.main.async {
                self.isRunning = false
                self.extraCleanup = refreshed
                self.actionResult = "旧日志清理完成：删除 \(res.removed) 项，释放 \(Format.bytes(res.reclaimedBytes))"
                self.actionResultIsWarning = (res.failed > 0 && res.removed == 0)
                self.refreshMetrics()
            }
        }
    }

    func cleanSelectedDevCaches() {
        let targets = Array(selectedDevCachePaths)
        guard !targets.isEmpty, !isRunning else { return }
        isRunning = true
        maintenanceQueue.async {
            let res = ExtraCleaner.cleanDevCacheDirs(targets)
            let refreshed = ExtraCleaner.scanAll(olderThanDays: 14)
            DispatchQueue.main.async {
                self.isRunning = false
                self.extraCleanup = refreshed
                self.selectedDevCachePaths = Set(refreshed.devCaches.map(\.path))
                self.actionResult = "开发缓存清理完成：处理 \(res.cleanedBundleCount) 项，释放 \(Format.bytes(res.reclaimedBytes))"
                self.actionResultIsWarning = (res.failed > 0 && res.removed == 0)
                self.refreshMetrics()
            }
        }
    }

    func emptyTrash() {
        guard !isRunning else { return }
        isRunning = true
        maintenanceQueue.async {
            let res = ExtraCleaner.emptyTrash()
            let refreshed = ExtraCleaner.scanAll(olderThanDays: 14)
            DispatchQueue.main.async {
                self.isRunning = false
                self.extraCleanup = refreshed
                self.actionResult = "废纸篓已清理：删除 \(res.removed) 项，释放 \(Format.bytes(res.reclaimedBytes))"
                self.actionResultIsWarning = (res.failed > 0 && res.removed == 0)
                self.refreshMetrics()
            }
        }
    }

    // MARK: 单项维护与卡死急救动作

    func restartCacheServices() {
        guard !isRunning else { return }
        isRunning = true
        status = "正在重启缓存服务…"
        detail = "仅重启当前用户的偏好与文件列表服务，系统会自动恢复"
        maintenanceQueue.async {
            let result = Maintenance.restartCacheServices()
            Logger.shared.log("缓存服务：\(result)")
            DispatchQueue.main.async {
                self.isRunning = false
                self.status = "缓存服务已处理"
                self.detail = result
                self.actionResult = result
                self.actionResultIsWarning = false
                self.refreshMetrics()
            }
        }
    }

    func refreshDesktop() {
        guard !isRunning else { return }
        isRunning = true
        maintenanceQueue.async {
            let result = Maintenance.refreshDesktop()
            Logger.shared.log("刷新桌面：\(result)")
            DispatchQueue.main.async {
                self.isRunning = false
                self.actionResult = result
                self.actionResultIsWarning = false
            }
        }
    }

    func runQuickAction(_ action: SystemQuickAction) {
        guard !isRunning else { return }
        pendingQuickAction = nil
        isRunning = true
        let snapshotProcesses = snapshot.allProcesses
        maintenanceQueue.async {
            let res = Maintenance.runSystemQuickAction(action.kind, allProcesses: snapshotProcesses)
            Logger.shared.log("卡死急救 [\(action.title)]：\(res.text)")
            Thread.sleep(forTimeInterval: 0.6)
            DispatchQueue.main.async {
                self.isRunning = false
                self.actionResult = res.text
                self.actionResultIsWarning = !res.ok
                self.refreshMetrics(forceProcesses: true)
            }
        }
    }

    func exportDiagnosticReport() {
        let snap = snapshot
        let prof = profile
        maintenanceQueue.async {
            let url = Maintenance.exportDiagnosticReport(snapshot: snap, profile: prof)
            DispatchQueue.main.async {
                self.lastReportURL = url
                if let url {
                    self.actionResult = "已导出诊断报告到桌面：\(url.lastPathComponent)"
                    self.actionResultIsWarning = false
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } else {
                    self.actionResult = "导出诊断报告失败，请检查桌面写入权限"
                    self.actionResultIsWarning = true
                }
            }
        }
    }

    // MARK: 用户自启项 (LaunchAgents)

    func refreshLaunchAgents() {
        guard !isLoadingLaunchAgents else { return }
        isLoadingLaunchAgents = true
        slowQueue.async {
            let items = SystemProbe.scanUserLaunchAgents()
            DispatchQueue.main.async {
                self.launchAgents = items
                self.isLoadingLaunchAgents = false
            }
        }
    }

    func toggleLaunchAgent(_ item: LaunchAgentItem) {
        let targetState = !item.isEnabled
        slowQueue.async {
            let res = LaunchAgentControl.setEnabled(item, enabled: targetState)
            let updated = SystemProbe.scanUserLaunchAgents()
            DispatchQueue.main.async {
                self.launchAgents = updated
                self.actionResult = res.text
                self.actionResultIsWarning = !res.ok
            }
        }
    }

    // MARK: 结束进程 / 进程树 / 交互式释放内存

    /// 安全候选：仅当前用户的常规应用或后台进程（绝对排除系统、输入法与 Apple XPC）。
    var memoryReleaseCandidates: [ProcessItem] {
        let threshold: Int64 = 150 * 1024 * 1024
        return Array(snapshot.memoryProcesses.filter {
            $0.isSafeReleaseCandidate && $0.memoryBytes >= threshold
        }.prefix(12))
    }

    func prepareMemoryReleaseSheet() {
        let candidates = memoryReleaseCandidates
        guard !candidates.isEmpty else { return }
        let defaults = candidates.filter { $0.pid != lastExternalAppPID }.map(\.pid)
        selectedMemoryReleasePIDs = Set(defaults)
        showMemoryReleaseSheet = true
    }

    var selectedMemoryReleaseTotalBytes: Int64 {
        memoryReleaseCandidates
            .filter { selectedMemoryReleasePIDs.contains($0.pid) }
            .reduce(0) { $0 + $1.memoryBytes }
    }

    func terminate(_ process: ProcessItem, force: Bool = false, includeTree: Bool = false) {
        guard process.canTerminate else { return }
        pendingTerminateProcess = nil
        pendingForceTerminate = false
        pendingTerminateTree = false
        if inspectedProcess?.pid == process.pid {
            inspectedProcess = nil
        }

        let allProcs = snapshot.allProcesses
        maintenanceQueue.async {
            let beforeMem = SystemProbe.memorySummary()

            let result: (text: String, ok: Bool)
            if includeTree {
                let treeRes = Maintenance.terminateProcessTree(root: process, allProcesses: allProcs, force: force)
                result = (treeRes.text, treeRes.ok)
            } else if process.terminatePolicy == .privilegedSystem {
                result = Maintenance.terminatePrivileged(pid: process.pid, force: force)
            } else {
                result = Maintenance.terminate(
                    pid: process.pid,
                    isRegularApp: process.kind == .app,
                    force: force
                )
            }

            Logger.shared.log("\(includeTree ? "结束进程树" : (force ? "强制结束" : "结束")) \(process.displayName) (PID \(process.pid), 策略 \(process.terminatePolicy.rawValue))：\(result.text)")

            Thread.sleep(forTimeInterval: includeTree ? 0.9 : 0.6)
            let stillAlive = Maintenance.isProcessAlive(pid: process.pid)
            let afterMem = SystemProbe.memorySummary()
            let compressedDelta = max(0, beforeMem.compressedGB - afterMem.compressedGB)
            let memNote = compressedDelta >= 0.05
                ? String(format: "，压缩内存释放 %.2f GB", compressedDelta)
                : ""

            DispatchQueue.main.async {
                if !stillAlive {
                    if process.terminatePolicy == .restartableSystem || process.terminatePolicy == .privilegedSystem {
                        self.actionResult = "系统组件 \(process.displayName) 已结束并触发自动恢复（原占用 \(process.memoryText)\(memNote)）"
                    } else {
                        self.actionResult = "\(process.displayName) 已退出（释放约 \(process.memoryText)\(memNote)）"
                    }
                    self.actionResultIsWarning = false
                } else if result.ok {
                    if process.terminatePolicy == .restartableSystem || process.terminatePolicy == .privilegedSystem {
                        self.actionResult = "\(process.displayName) 已触发重启恢复（当前已由系统重新拉起）"
                        self.actionResultIsWarning = false
                    } else {
                        self.actionResult = "\(process.displayName)：\(result.text)，但进程尚未退出（可能有未保存弹窗或处于内核 U 状态）"
                        self.actionResultIsWarning = true
                    }
                } else {
                    self.actionResult = "\(process.displayName)：\(result.text)"
                    self.actionResultIsWarning = true
                }
                self.refreshMetrics(forceProcesses: true)
            }
        }
    }

    /// 批量结束用户勾选的高内存进程，并核验实际退出数量与压缩内存变化。
    func terminateSelectedMemoryHogs() {
        let targets = memoryReleaseCandidates.filter { selectedMemoryReleasePIDs.contains($0.pid) }
        guard !targets.isEmpty, !isRunning else { return }

        showMemoryReleaseSheet = false
        isRunning = true
        status = "正在释放所选进程内存…"
        detail = "向已勾选的 \(targets.count) 个进程发送退出指令，并核验退出状态"

        maintenanceQueue.async {
            let beforeMem = SystemProbe.memorySummary()

            for item in targets {
                let res = Maintenance.terminate(
                    pid: item.pid,
                    isRegularApp: item.kind == .app,
                    force: false
                )
                Logger.shared.log("释放内存：\(item.displayName) (PID \(item.pid), \(item.memoryText))：\(res.text)")
            }

            Thread.sleep(forTimeInterval: 0.8)

            var exitedCount = 0
            var stillAliveNames: [String] = []
            var actualFreed: Int64 = 0

            for item in targets {
                if !Maintenance.isProcessAlive(pid: item.pid) {
                    exitedCount += 1
                    actualFreed += item.memoryBytes
                } else {
                    stillAliveNames.append(item.displayName)
                }
            }

            let afterMem = SystemProbe.memorySummary()
            let compressedDelta = max(0, beforeMem.compressedGB - afterMem.compressedGB)
            let compNote = compressedDelta >= 0.05
                ? String(format: "，压缩内存减少 %.2f GB", compressedDelta)
                : ""

            Logger.shared.log("释放内存核验：实际退出 \(exitedCount)/\(targets.count)，释放约 \(Format.bytes(actualFreed))\(compNote)，未退出：\(stillAliveNames.joined(separator: "、"))")

            DispatchQueue.main.async {
                self.isRunning = false
                self.selectedMemoryReleasePIDs.removeAll()
                self.status = "内存释放完成"
                if stillAliveNames.isEmpty {
                    self.detail = "已成功退出全部 \(exitedCount) 个所选进程"
                    self.actionResult = "已退出 \(exitedCount) 个进程，释放约 \(Format.bytes(actualFreed))\(compNote)"
                    self.actionResultIsWarning = false
                } else {
                    self.detail = "已退出 \(exitedCount)/\(targets.count) 个；未退出：\(stillAliveNames.joined(separator: "、"))（可能有未保存内容或忽略退出信号）"
                    self.actionResult = "实际退出 \(exitedCount)/\(targets.count) 个，释放约 \(Format.bytes(actualFreed))\(compNote)"
                    self.actionResultIsWarning = (exitedCount == 0)
                }
                self.refreshMetrics(forceProcesses: true)
            }
        }
    }

    func showLog() {
        NSWorkspace.shared.open(Logger.shared.fileURL)
    }

    func revealExecutable(_ process: ProcessItem) {
        let url = URL(fileURLWithPath: process.executablePath)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func revealPath(_ path: String) {
        let url = URL(fileURLWithPath: path)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
