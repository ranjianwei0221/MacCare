import AppKit
import Combine
import Foundation

/// 状态与调度层：所有 @Published 写入回到主线程；采集串行化，合并重复刷新请求。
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
    @Published var detail = "检查会读取最新指标并扫描过期缓存，结束应用或清理文件均需你确认。"
    @Published var actionResult = ""
    @Published var actionResultIsWarning = false

    // 窗口可见性（菜单栏常驻模式在主窗口关闭后自动降级为 10 秒超轻量采集）
    @Published var isMainWindowVisible = true

    // 进程管理与分级强杀
    @Published var processSort: ProcessSort = .cpu
    @Published var processFilter: ProcessFilter = .all
    @Published var processSearchText = ""
    @Published var pendingTerminateProcess: ProcessItem? {
        didSet {
            guard let p = pendingTerminateProcess else { return }
            exitPlan = Maintenance.plan(p, tree: pendingTerminateTree, all: snapshot.allProcesses)
        }
    }
    private(set) var exitPlan: [ProcessItem] = []
    @Published var reviewedFiles: ReviewList?
    @Published var markedPaths = Set<String>()
    @Published var deleteConfirmed = false
    @Published var pendingAgent: LaunchAgentItem?
    @Published var smartReport: SmartOptimizeReport?
    @Published var grouped = true
    @Published var expanded = Set<Int32>()
    @Published var minutes = 30
    private(set) var groups = [AppGroup]()
    private var monitor = Monitor()
    var history: [Trend] { monitor.history }
    private var disk = DiskCache()
    private var sampling = false
    private var queued = false
    private var queuedFull = false
    private var queuedDisk = false
    private var callbacks: [(MetricsSnapshot) -> Void] = []
    @Published private(set) var memoryList: [ProcessItem] = []
    var busy: Bool { isRunning || isScanningCaches || isScanningExtraCleanup }
    @Published var pendingForceTerminate = false
    @Published var pendingTerminateTree = false
    @Published var inspectedProcess: ProcessItem?

    // 系统组件急救确认与菜单栏内联确认
    @Published var pendingQuickAction: SystemQuickAction?

    @Published var menuBarConfirmAction: SystemQuickAction?
    @Published var confirmCleanDev = false

    // 释放内存（交互式勾选 Sheet）
    @Published var showMemoryReleaseSheet = false
    @Published var selectedMemoryReleasePIDs: Set<Int32> = []

    // 缓存扫描与按应用勾选清理
    @Published var cacheDaysThreshold: Int = 7 {
        didSet {
            if oldValue != cacheDaysThreshold {
                cacheScan = nil
                selectedCacheBundles = []
                lastCheckSteps = []
                status = "过期天数已更新"
                detail = "请重新扫描"
                progress = 0
                actionResult = ""
            }
        }
    }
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
            front.processIdentifier != getpid()
        {
            lastExternalAppPID = front.processIdentifier
        }
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                app.processIdentifier != getpid()
            else { return }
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
                    !self.isScanningExtraCleanup
                else { return }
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
            // 常驻时降至 10 秒，持续高负载时补采进程。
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

    func refreshMetrics(
        forceProcesses: Bool = false, forceDisk: Bool = false, after: ((MetricsSnapshot) -> Void)? = nil
    ) {
        if sampling {
            queued = true
            queuedFull = queuedFull || forceProcesses
            queuedDisk = queuedDisk || forceDisk
            if let after { callbacks.append(after) }
            return
        }
        sampling = true
        let full = forceProcesses || (isMainWindowVisible && selectedTab < 3) || monitor.alert
        let apps = full ? collectRunningAppsMap() : [:]
        probeQueue.async {
            let fresh = SystemProbe.collect(
                sampler: self.cpuSampler, includeProcesses: full, diskCache: self.disk, forceDisk: forceDisk,
                runningApps: apps)
            let groups = full ? AppGroup.build(fresh.allProcesses) : []
            DispatchQueue.main.async {
                var next = fresh
                if !full {
                    let old = self.snapshot
                    next.allProcesses = old.allProcesses
                    next.processes = old.processes
                    next.memoryProcesses = old.memoryProcesses
                    next.totalProcessCount = old.totalProcessCount
                    next.processDate = old.processDate
                    next.processesAvailable = old.processesAvailable
                    if let date = old.processDate, fresh.sampledAt.timeIntervalSince(date) <= 18 {
                        next.freezeSuspects = old.freezeSuspects
                        next.ppidFanOuts = old.ppidFanOuts
                        next.kernelTaskHint = old.kernelTaskHint
                    }
                } else {
                    self.groups = groups
                }
                if next.cpu == nil { next.cpu = self.snapshot.cpu }
                self.monitor.record(&next, processes: full)
                self.snapshot = next
                self.health = Health.evaluate(next)
                self.sampling = false
                if self.queued {
                    let pending = self.callbacks
                    let needFull = self.queuedFull
                    let needDisk = self.queuedDisk
                    self.queued = false
                    self.queuedFull = false
                    self.queuedDisk = false
                    self.callbacks = []
                    self.refreshMetrics(forceProcesses: needFull, forceDisk: needDisk) { value in
                        pending.forEach { $0(value) }
                    }
                }
                after?(next)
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

    func optimize() {
        guard !busy, !showCacheCleanSheet, reviewedFiles == nil, !showMemoryReleaseSheet else { return }
        isRunning = true
        isScanningCaches = true
        status = "正在读取最新系统指标…"
        detail = "检查期间不退出应用、不删除文件，也不刷新网络设置。"
        actionResult = ""
        progress = 0.1
        lastCheckSteps = []
        let days = cacheDaysThreshold
        refreshMetrics(forceProcesses: true, forceDisk: true) { m in
            let high = m.sustainedLoad || m.loadInfo.isOverloaded
            let count = m.freezeSuspects.count
            let load = String(format: "%.2f / %d 核", m.loadInfo.load1, m.loadInfo.logicalCores)
            let results = [
                CheckStepResult(
                    title: "负载与进程",
                    summary: m.processesAvailable
                        ? "负载 \(load) · 持续异常 \(count) 项 · 进程采样 \(Format.time(m.sampledAt))" : "进程数据暂不可用",
                    ok: m.processesAvailable && !high && count == 0),
                CheckStepResult(
                    title: "内存压力",
                    summary: "\(m.memoryPressure.label) · 已压缩 " + String(format: "%.1f GB", m.memoryCompressedGB),
                    ok: m.memoryPressure == .normal),
                CheckStepResult(
                    title: "磁盘可用", summary: m.diskFreeGB >= 0 ? String(format: "%.1f GB", m.diskFreeGB) : "无法读取",
                    ok: m.diskFreeGB >= 25),
            ]
            self.lastCheckSteps = results
            self.progress = 0.65
            self.status = "扫描 \(days) 天前的缓存…"
            self.maintenanceQueue.async {
                let scan = CacheScanner.scan(olderThanDays: days)
                let note =
                    "\(scan.count) 个可选文件 · \(Format.bytes(scan.totalBytes))" + (scan.incomplete ? " · 部分目录未扫完" : "")
                Logger.shared.log("只读体检 · \(note)")
                DispatchQueue.main.async {
                    self.cacheScan = scan
                    self.lastCheckSteps =
                        results + [CheckStepResult(title: "缓存扫描", summary: note, ok: !scan.incomplete)]
                    self.isRunning = false
                    self.isScanningCaches = false
                    self.progress = 1
                    self.status = "系统体检完成"
                    self.detail = Health.evaluate(m).recommendation
                    self.result("未更改系统设置或删除文件。可在下方选择要处理的项目。", true)
                }
            }
        }
    }
    func smartOptimize() {
        guard !busy, !showCacheCleanSheet, reviewedFiles == nil, !showMemoryReleaseSheet else { return }
        isRunning = true
        isScanningCaches = true
        smartReport = nil
        lastCheckSteps = []
        actionResult = ""
        progress = 0.08
        status = "智能优化：正在采集系统状态…"
        detail = "将进行双次核验采样，自动识别并结束卡死或持续异常进程。"
        let days = cacheDaysThreshold
        let frontPID = lastExternalAppPID

        refreshMetrics(forceProcesses: true, forceDisk: true) { sample1 in
            let beforeHealth = Health.evaluate(sample1)
            self.progress = 0.28
            self.status = "正在进行二次核验采样，过滤瞬时波动…"
            self.maintenanceQueue.async {
                Thread.sleep(forTimeInterval: 1.5)
                let apps = DispatchQueue.main.sync { self.collectRunningAppsMap() }
                var sample2 = SystemProbe.collect(
                    sampler: self.cpuSampler, includeProcesses: true, diskCache: self.disk, forceDisk: false,
                    runningApps: apps)
                if sample2.cpu == nil { sample2.cpu = sample1.cpu }
                let liveByPID = Dictionary(
                    sample2.allProcesses.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
                sample2.freezeSuspects = sample1.freezeSuspects.filter { suspect in
                    guard let live = liveByPID[suspect.process.pid] else { return false }
                    return live.stamp == suspect.process.stamp
                        && live.executablePath == suspect.process.executablePath
                }

                let candidates = SmartOptimizer.detectAbnormal(
                    sample1: sample1, sample2: sample2, frontmostPID: frontPID)
                let pendingPriv = candidates.filter(\.requiresAdmin)
                let zombies = candidates.filter { $0.category == .zombieProcess }

                DispatchQueue.main.async {
                    self.progress = 0.52
                    self.status = "正在自动处理异常进程…"
                }
                let handled = SmartOptimizer.executeAutoTerminate(candidates)

                DispatchQueue.main.async {
                    self.progress = 0.72
                    self.status = "正在刷新 DNS 并扫描过期缓存…"
                }
                let dns = Maintenance.flushDNS()
                let scan = CacheScanner.scan(olderThanDays: days)

                DispatchQueue.main.async {
                    self.progress = 0.88
                    self.status = "正在复测优化后系统状态…"
                    self.refreshMetrics(forceProcesses: true, forceDisk: true) { afterSnap in
                        let afterHealth = Health.evaluate(afterSnap)
                        let exitedCount = handled.filter(\.succeeded).count
                        let procSummary: String
                        if handled.isEmpty && pendingPriv.isEmpty && zombies.isEmpty {
                            procSummary = "未发现持续异常或卡死进程"
                        } else {
                            var bits: [String] = []
                            if !handled.isEmpty { bits.append("已自动处理 \(exitedCount)/\(handled.count) 项") }
                            if !pendingPriv.isEmpty { bits.append("需管理员授权 \(pendingPriv.count) 项") }
                            if !zombies.isEmpty { bits.append("僵尸进程 \(zombies.count) 项") }
                            procSummary = bits.joined(separator: " · ")
                        }
                        let scanNote =
                            "\(scan.count) 个可选文件 · \(Format.bytes(scan.totalBytes))"
                            + (scan.incomplete ? " · 部分目录未扫完" : "")
                        let steps = [
                            CheckStepResult(
                                title: "异常进程智能处置",
                                summary: procSummary,
                                ok: pendingPriv.isEmpty && handled.allSatisfy(\.succeeded)),
                            CheckStepResult(
                                title: "DNS 缓存刷新",
                                summary: dns.text,
                                ok: dns.ok),
                            CheckStepResult(
                                title: "缓存扫描",
                                summary: scanNote,
                                ok: !scan.incomplete),
                            CheckStepResult(
                                title: "健康评分变化",
                                summary: "\(beforeHealth.score) → \(afterHealth.score) · 内存压力 \(sample1.memoryPressure.label) → \(afterSnap.memoryPressure.label)",
                                ok: afterHealth.score >= 80),
                        ]
                        let report = SmartOptimizeReport(
                            executedAt: Date(),
                            beforeHealthScore: beforeHealth.score,
                            afterHealthScore: afterHealth.score,
                            beforeCPU: sample1.cpu,
                            afterCPU: afterSnap.cpu,
                            beforeMemoryPressure: sample1.memoryPressure,
                            afterMemoryPressure: afterSnap.memoryPressure,
                            handledProcesses: handled,
                            pendingPrivilegedProcesses: pendingPriv,
                            zombieProcesses: zombies,
                            dnsFlushed: dns.ok,
                            dnsMessage: dns.text,
                            cacheScan: scan,
                            steps: steps
                        )
                        Logger.shared.log("智能优化完成 · \(report.summary)")
                        self.cacheScan = scan
                        self.lastCheckSteps = steps
                        self.smartReport = report
                        self.isRunning = false
                        self.isScanningCaches = false
                        self.progress = 1.0
                        self.status = "智能优化完成"
                        self.detail = report.summary
                        self.result(report.summary, pendingPriv.isEmpty && handled.allSatisfy(\.succeeded))
                    }
                }
            }
        }
    }
    func terminateSmartPrivileged() {
        guard let report = smartReport, !report.pendingPrivilegedProcesses.isEmpty, !busy else { return }
        let pending = report.pendingPrivilegedProcesses
        let targets = pending.map(\.process)
        isRunning = true
        actionResult = "正在请求管理员授权结束异常系统进程…"
        actionResultIsWarning = false
        maintenanceQueue.async {
            let res = Maintenance.requestExit(targets, force: true, tree: false, escalate: true)
            Logger.shared.log("智能优化 · 管理员结束系统进程 · \(res.text)")
            DispatchQueue.main.async {
                self.isRunning = false
                if var updated = self.smartReport {
                    var stillPending: [AbnormalCandidate] = []
                    for candidate in pending {
                        let p = candidate.process
                        let exited =
                            !Maintenance.isProcessAlive(pid: p.pid)
                            || (ProcessStamp.read(p.pid).map { $0 != p.stamp } ?? false)
                        if exited {
                            updated.handledProcesses.append(
                                SmartProcessActionResult(
                                    id: p.pid,
                                    process: p,
                                    reason: candidate.reason,
                                    method: "管理员已强制结束",
                                    succeeded: true,
                                    detail: "\(p.displayName) (PID \(p.pid)) 已退出（系统组件将按需自动重启）"
                                ))
                        } else {
                            stillPending.append(candidate)
                        }
                    }
                    updated.pendingPrivilegedProcesses = stillPending
                    self.smartReport = updated
                }
                self.result(res.text, res.ok)
                self.refreshMetrics(forceProcesses: true)
            }
        }
    }
    func result(_ text: String, _ ok: Bool) {
        actionResult = text
        actionResultIsWarning = !ok
    }
    func scanCaches() {
        guard !busy else { return }
        isScanningCaches = true
        cacheScan = nil
        actionResult = ""
        let days = cacheDaysThreshold
        maintenanceQueue.async {
            let scan = CacheScanner.scan(olderThanDays: days)
            Logger.shared.log(
                "缓存扫描（>\(days)天）：检查 \(scan.scannedCount) 项，可清理 \(scan.bundles.count) 个目录 / \(scan.count) 项 / \(Format.bytes(scan.totalBytes))，跳过 \(scan.skippedBundles.count) 个受保护目录"
            )
            DispatchQueue.main.async {
                self.cacheScan = scan
                self.isScanningCaches = false
                self.actionResult =
                    scan.isEmpty
                    ? "扫描完成：未发现 \(days) 天前的过期缓存"
                    : "扫描完成：\(scan.bundles.count) 个目录共 \(scan.count) 项（\(Format.bytes(scan.totalBytes))）"
                self.actionResultIsWarning = false
            }
        }
    }

    func prepareCacheCleanSheet() {
        guard let scan = cacheScan, !scan.isEmpty else { return }
        selectedCacheBundles = []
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

    private func performClean(_ run: @escaping () -> CleanResult) {
        guard !busy else { return }
        isRunning = true
        status = "正在复核并清理文件…"
        detail = "跳过已被修改、替换或移走的文件。"
        progress = 0
        lastCheckSteps = []
        maintenanceQueue.async {
            let res = run()
            DispatchQueue.main.async {
                self.cacheScan = nil
                self.extraCleanup = nil
                self.selectedDevCachePaths = []
                self.selectedCacheBundles = []
                self.isRunning = false
                self.status = "清理完成"
                self.progress = 1
                self.detail = res.message
                self.result(res.message, res.failed == 0 && res.skipped == 0)
                self.refreshMetrics(forceDisk: true)
            }
        }
    }
    func cleanSelectedCaches() {
        guard let s = cacheScan, s.daysThreshold == cacheDaysThreshold, !busy else { return }
        let selected = s.bundles.filter { selectedCacheBundles.contains($0.bundleName) }
        guard !selected.isEmpty else { return }
        showCacheCleanSheet = false
        performClean { CacheScanner.clean(bundles: selected) }
    }
    func scanExtraCleanup() {
        guard !busy else { return }
        isScanningExtraCleanup = true
        extraCleanup = nil
        selectedDevCachePaths = []
        maintenanceQueue.async {
            let scan = ExtraCleaner.scanAll()
            DispatchQueue.main.async {
                self.extraCleanup = scan
                self.isScanningExtraCleanup = false
                self.result(scan.incomplete ? "部分目录不可读或已达到扫描上限，仅列出核实的文件。" : "深度扫描完成，未改动文件。", !scan.incomplete)
            }
        }
    }
    func review(_ trash: Bool) {
        guard let scan = extraCleanup, !busy else { return }
        markedPaths.removeAll()
        deleteConfirmed = false
        reviewedFiles = ReviewList(trash: trash, files: trash ? scan.trashFiles : scan.oldLogFiles)
    }
    func deleteReviewed(_ review: ReviewList) {
        guard !busy, reviewedFiles?.id == review.id else { return }
        let files = review.files.filter { markedPaths.contains($0.id) }
        guard !files.isEmpty else { return }
        reviewedFiles = nil
        markedPaths = []
        performClean {
            let root = review.trash ? ExtraCleaner.trashRoot : ExtraCleaner.logsRoot
            return SafeFiles.clean([(root, files)], kind: review.trash ? .trash : .logs)
        }
    }
    func cleanSelectedDevCaches() {
        guard let s = extraCleanup else { return }
        let targets = s.devCaches.filter { selectedDevCachePaths.contains($0.path) }
        performClean { ExtraCleaner.cleanDev(targets) }
    }
    func restartCacheServices() { pendingQuickAction = .cache }
    func refreshDesktop() { pendingQuickAction = .desktop }
    func runQuickAction(_ action: SystemQuickAction) {
        guard !busy else { return }
        isRunning = true
        result("正在处理 · \(action.title)", true)
        maintenanceQueue.async {
            let res = Maintenance.runAction(action.kind)
            Logger.shared.log("\(action.title) · \(res.text)")
            DispatchQueue.main.async {
                self.result(res.text, res.ok)
                self.isRunning = false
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
        guard !isLoadingLaunchAgents else { return }
        isLoadingLaunchAgents = true
        let targetState = !item.isEnabled
        slowQueue.async {
            let res = LaunchAgentControl.setEnabled(item, enabled: targetState)
            let updated = SystemProbe.scanUserLaunchAgents()
            DispatchQueue.main.async {
                self.isLoadingLaunchAgents = false
                self.launchAgents = updated
                self.actionResult = res.text
                self.actionResultIsWarning = !res.ok
            }
        }
    }

    var memoryReleaseCandidates: [ProcessItem] {
        snapshot.allProcesses.filter {
            $0.isSafeReleaseCandidate && $0.canTerminate && $0.memoryBytes >= 150 * 1024 * 1024
        }.sorted { $0.memoryBytes > $1.memoryBytes }
    }
    func prepareMemoryReleaseSheet() {
        guard !busy else { return }
        refreshMetrics(forceProcesses: true) { _ in
            guard !self.busy else { return }
            self.memoryList = self.memoryReleaseCandidates
            self.selectedMemoryReleasePIDs = []
            if self.memoryList.isEmpty {
                self.result("没有占用超过 150 MB 的可选普通应用。", true)
            } else {
                self.showMemoryReleaseSheet = true
            }
        }
    }
    var selectedMemoryReleaseTotalBytes: Int64 {
        memoryList.filter { selectedMemoryReleasePIDs.contains($0.pid) }.reduce(0) { $0 + $1.memoryBytes }
    }
    func terminateSelectedMemoryHogs() {
        let targets = memoryList.filter {
            selectedMemoryReleasePIDs.contains($0.pid) && $0.kind == .app && $0.isSafeReleaseCandidate
        }
        showMemoryReleaseSheet = false
        selectedMemoryReleasePIDs = []
        exit(targets, force: false, tree: false)
    }
    func terminate(_ process: ProcessItem, force: Bool, includeTree: Bool) {
        let targets = exitPlan
        guard targets.last == process else { return }
        pendingTerminateProcess = nil
        pendingForceTerminate = false
        pendingTerminateTree = false
        exit(targets, force: force, tree: includeTree, escalate: false)
    }
    private func exit(_ targets: [ProcessItem], force: Bool, tree: Bool, escalate: Bool = false) {
        guard !targets.isEmpty, !busy else { return }
        isRunning = true
        actionResult = "正在确认进程身份与退出状态…"
        maintenanceQueue.async {
            let res = Maintenance.requestExit(targets, force: force, tree: tree, escalate: escalate)
            Logger.shared.log("退出请求 · \(res.text)")
            DispatchQueue.main.async {
                self.isRunning = false
                self.result(res.text, res.ok)
                self.refreshMetrics(forceProcesses: true)
            }
        }
    }
    func showLog() {
        let file = Logger.shared.fileURL
        guard FileManager.default.fileExists(atPath: file.path) else {
            result("暂无记录。完成一次体检后即可查看。", true)
            return
        }
        NSWorkspace.shared.open(file)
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
